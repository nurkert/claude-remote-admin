# Security & hardening — design notes

This document explains *why* the service is built the way it is, what every systemd
directive does, the two security postures, and the non-obvious failure modes the setup
script already works around (each one was a real debugging session).

---

## Threat model

The account is protected by OAuth — a stolen session isn't the main worry. The real risk is
**prompt injection**: the agent runs commands, and if it ingests untrusted text (a web page
you ask it to read, a cloned repo, an issue, an MCP tool result) containing hidden
instructions, those execute with the **service user's** privileges.

- As `root`: total compromise of the host.
- As a hardened, non-root user: limited blast radius.
- As a user with `sudo` **but per-action approval**: powerful, but nothing runs without a
  human tap — injection can't act silently.

That last option is what **Admin mode** plus `--permission-mode default` buys you.

---

## The two postures

### Sandbox (`ADMIN_MODE=no`, default)

Non-root service user, no sudo, plus the full systemd hardening block below. The agent can
work in its workspace and run user-level commands, but cannot touch `/etc`, install
packages, manage services, or escalate. Good for "Claude as a coding assistant on a box."

### Admin (`ADMIN_MODE=yes`)

The service user gets `NOPASSWD: ALL` sudo (`/etc/sudoers.d/claude-remote-admin`), and the
sandbox is **lifted**. This is required, not optional: `NoNewPrivileges=true` blocks `sudo`
from escalating at all, and `ProtectSystem=full` makes `/etc` read-only **even for sudo'd
writes** (the mount is read-only for the whole service cgroup). So full admin means removing
that hardening. The safety net moves from the kernel sandbox to **your approval in the app**.

---

## Every directive, explained

```ini
[Unit]
After=/Wants=network-online.target   # bridge needs outbound DNS+HTTPS before it starts
StartLimitIntervalSec=600            # on broken credentials, don't restart forever:
StartLimitBurst=20                   #   after 20 tries in 10min -> land cleanly in 'failed'

[Service]
User/Group=claude                    # dedicated, password-locked user (not root, not you)
WorkingDirectory=/opt/claude-workspace   # a trusted dir; untrusted dir fails SILENTLY
Environment=HOME=...                 # systemd doesn't set $HOME; Claude needs it for creds
Environment=PATH=...                 # explicit PATH so subprocesses (bash, git) work
Environment=TERM=dumb                # without it, Claude renders a TUI and redraws ~1x/s ->
                                     #   ~430k journal lines/day. dumb = quiet headless.
ExecStart=... remote-control --capacity 1 --permission-mode default
Restart=always / RestartSec=10       # recover from crashes, net drops, OOM
StandardOutput=null                  # discard startup noise, keep journal clean
StandardError=journal                # real errors stay visible via journalctl

# Hardening (sandbox mode only)
NoNewPrivileges=true                 # no setuid/setgid privilege gain  (BLOCKS sudo!)
PrivateTmp=true                      # isolated /tmp
ProtectSystem=full                   # /usr,/boot,/etc read-only        (blocks /etc writes!)
ProtectKernelTunables/Modules=true   # no sysctl writes, no module loading
ProtectControlGroups=true            # no cgroup tampering
RestrictSUIDSGID/Realtime=true       # daemon hardening primitives
LockPersonality=true
RestrictAddressFamilies=...          # only the socket types actually needed
PrivateDevices/ProtectClock=true     # no raw devices, no clock changes
ProtectHostname/KernelLogs=true
ProtectProc=invisible                # other processes hidden in /proc (less recon surface)
SystemCallArchitectures=native       # block non-native syscall ABIs

# Resource limits (both modes)
MemoryHigh=80% / MemoryMax=95%       # soft/hard cap as % of RAM -> protects the host from OOM
TasksMax=4096                        # fork-bomb / runaway-subprocess ceiling
```

`SystemCallFilter` is intentionally **not** set: an agent that launches arbitrary
tools/compilers would otherwise hit unexpected syscall walls.

---

## Non-obvious failure modes (already handled)

These each look like "it just doesn't work" with no useful error. The script handles all of
them; they're documented here so you understand the machine.

1. **The silent `Enable Remote Control? (y/n)` prompt.**
   On first run, `remote-control` asks for consent interactively. Under systemd stdin is
   `/dev/null`, so it reads EOF, treats it as "no", and **exits 0** — `Restart=always` then
   loops clean starts forever with no error line. Fix: pre-set `remoteDialogSeen: true` in
   the service user's `~/.claude.json`. Symptom without the fix: `status` shows
   `activating (auto-restart)` with `code=exited, status=0/SUCCESS`.

2. **"Unable to determine your organization for Remote Control eligibility."**
   The OAuth token alone isn't enough; the org/eligibility info lives in the `oauthAccount`
   block of `~/.claude.json`. A fresh `claude auth login` writes it. (If you ever migrate a
   login by hand, copy that block too — not just `.credentials.json`.)

3. **Untrusted workspace fails silently.**
   Starting `remote-control` from a directory the user hasn't trusted just... doesn't
   register. Fix: mark the workspace trusted (`hasTrustDialogAccepted: true`) up front.

4. **Environment ID changes every restart → app fills with dead "device" entries.**
   The environment is kept stable by `~/.claude/projects/<dir>/bridge-pointer.json`, which is
   only written when a session is **pre-created** in the workspace. So do **not** pass
   `--no-create-session-in-dir`: without the pointer, every start registers a brand-new
   environment and your app accumulates offline ghosts.

5. **Shared/copied credentials cause recurring `401`s.**
   Two OS users with copies of the same token rotate each other's refresh token on renewal.
   Always give the service user its **own** `claude auth login` (same account, separate
   device). See the README's robustness note.

6. **Crash loop on expired login would spam restarts/alerts.**
   The healthcheck detects the `start-limit-hit` state and notifies **once** instead of
   restarting every 3 minutes. Recover with `systemctl reset-failed claude-remote` after you
   re-login.

---

## Recovering a broken login

```bash
sudo runuser -l claude -c 'claude auth status'        # check
sudo runuser -l claude -c 'claude auth login --claudeai'   # re-login (interactive)
sudo systemctl reset-failed claude-remote
sudo systemctl restart claude-remote
```

## Temporary debug (logs plaintext message content — remove after!)

Add to `ExecStart`: `--debug-file /home/claude/rc.debug.log --verbose`, restart, inspect,
then remove the flags and `rm -f /home/claude/rc.debug.log`.
