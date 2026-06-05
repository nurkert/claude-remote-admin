# claude-remote-admin

Run **Claude Code** as a persistent, auto-healing background service on a Linux box — a
VPS, a Raspberry Pi, a home server — and drive it from the **Claude mobile app** or
**claude.ai/code**. Optionally let Claude become a **full root system administrator** of
that host, with **per-action approval** as the safety net.

One script sets up a hardened `systemd` service that:

- survives crashes (`Restart=always`) and **reboots** (`enable` + boot autostart),
- self-heals when the bridge dies but the process lingers (healthcheck timer),
- keeps a **stable environment** so the app always shows the same device,
- doesn't flood the journal, and
- runs under a **dedicated user** — not your login, not root (unless you opt in).

---

## ⚠️ Security model — read this first

Claude Code executes commands. A remote agent that can run `sudo` on your host is powerful
**and** risky. The real threat isn't a stolen account (that's protected by auth) — it's
**prompt injection**: if the agent reads untrusted content (a web page, a foreign repo, an
issue, an MCP tool result) with hidden instructions, those run with the agent's privileges.

This repo gives you two postures:

| Mode | What Claude can do | Blast radius if injected | Set with |
|---|---|---|---|
| **Sandbox** (default) | Code inside the workspace, run user-level commands | Limited (non-root, `/etc` read-only, no privilege gain) | `ADMIN_MODE=no` |
| **Admin** | Everything: packages, services, configs, Docker, firewall | **Full host** — mitigated only by approval | `ADMIN_MODE=yes` |

**If you choose Admin, keep `PERMISSION_MODE=default`.** Then Claude asks before every
action and nothing runs without your tap in the app. That approval is your protection once
the sandbox is lifted. Don't point an autonomous (`bypassPermissions`) admin agent at a
production box unless you fully accept the risk.

---

## Requirements

- A Linux host with **systemd** and `curl`.
- A **Claude subscription** (Pro / Max / Team) — Remote Control needs it.
- The Claude mobile app paired to the same account (one-time), or use claude.ai/code.
- Raspberry Pi: a **64-bit OS** (the native installer ships arm64, not armhf).

## Quick start

```bash
# Sandbox (safe default):
sudo bash setup-claude-remote.sh

# Full admin with per-action approval (what you probably want for a personal server):
sudo ADMIN_MODE=yes SVC_HOSTNAME=myserver bash setup-claude-remote.sh
```

The script pauses **once** for an interactive login as the service user (its own account
token — see *Robustness* below). Sign in with the URL/code flow, and you're done. Then open
the app, pick the environment named after your host, and start a session.

## Configuration

All values are env-overridable (or edit the top of the script):

| Variable | Default | Meaning |
|---|---|---|
| `ADMIN_MODE` | `no` | `yes` = passwordless sudo + sandbox lifted (full host admin) |
| `PERMISSION_MODE` | `default` | `default` = ask before each action (recommended). Others: `acceptEdits`, `bypassPermissions`, `plan` |
| `SVC_USER` | `claude` | Dedicated OS user the service runs as |
| `SVC_HOSTNAME` | *(unset)* | If set, becomes the hostname = the device name shown in the app |
| `WORKSPACE` | `/opt/claude-workspace` | Trusted working directory |
| `CAPACITY` | `1` | Max concurrent sessions (1 = exactly one) |
| `HEALTH_INTERVAL` | `3min` | Healthcheck cadence |

## How it stays up (robustness)

| Event | Recovery |
|---|---|
| Process crash / OOM | `Restart=always`, 10s |
| Reboot | `systemctl enable` → starts on boot |
| Bridge alive but connection dead | Healthcheck timer restarts it |
| Login expired / broken | Healthcheck notifies **once** (no restart loop), then waits for you |
| App device entry | **Stable** across restarts via `bridge-pointer.json` — same environment every time |

Optional **push alerts**: drop an [ntfy.sh](https://ntfy.sh) topic URL into
`/etc/default/claude-remote` (`CLAUDE_REMOTE_NTFY_URL`) and get pinged if it ever dies.

## App behavior: environment vs session

- The **environment** (your host) is the always-on part. It stays registered and survives
  reboots — you always see the same one.
- A **session** is a single chat. After a reboot/restart, old sessions are dead; just start
  a new one under your environment. The device itself is always there.

## Robustness note: dedicated login, not credential copying

The service user logs in with **its own** account token. Do **not** copy
`~/.claude/.credentials.json` from another user: Claude's OAuth refresh tokens rotate, so two
users sharing one token invalidate each other → recurring `401`s and a churning environment
ID. A separate login (still the same account, just another "device") decouples them and keeps
everything stable.

## Raspberry Pi notes

Works the same on Raspberry Pi OS (64-bit) — systemd, `hostnamectl`, `ss`, percentage memory
limits all behave identically. Just make sure you're on the 64-bit image. A Pi at home makes
a great always-on personal admin box.

## Troubleshooting

```bash
sudo systemctl status claude-remote
sudo journalctl -u claude-remote -f
sudo journalctl -t claude-remote-health        # healthcheck messages
systemctl list-timers claude-remote-health.timer

# Is the bridge talking to Anthropic?
sudo ss -tnp state established | grep ':443'
```

See [`docs/SECURITY-AND-HARDENING.md`](docs/SECURITY-AND-HARDENING.md) for the design
rationale, every hardening directive explained, and the non-obvious gotchas this script
already handles for you.

## License

MIT — see [LICENSE](LICENSE).

> Not affiliated with Anthropic. "Claude" and "Claude Code" are trademarks of Anthropic.
