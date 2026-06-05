#!/usr/bin/env bash
#
# setup-claude-remote.sh
# ----------------------
# Run "claude remote-control" as a persistent, auto-healing systemd service under a
# dedicated user, so you can drive a Claude Code session on a Linux box (VPS, Raspberry
# Pi, home server) from the Claude mobile app or claude.ai/code.
#
# Two security postures, your choice (ADMIN_MODE below):
#   - SANDBOX (default): hardened, non-root, limited blast radius. Good for coding.
#   - ADMIN: the service user gets passwordless sudo and the sandbox is lifted, so Claude
#            can administer the whole host. Safe(r) only with per-action approval
#            (--permission-mode default): nothing runs without your tap in the app.
#
# Tested on: Debian 12 / Ubuntu 24.04 (x86_64) and Raspberry Pi OS 64-bit (arm64),
# Claude Code native installer.
#
# Usage (as root):   sudo ADMIN_MODE=yes bash setup-claude-remote.sh
# Idempotent: safe to re-run.

set -euo pipefail

# ---------------------------------------------------------------------------
# Configuration (override via env or edit here)
# ---------------------------------------------------------------------------
SVC_USER="${SVC_USER:-claude}"                     # dedicated service user
SVC_HOSTNAME="${SVC_HOSTNAME:-}"                   # set hostname = name shown in the app (empty = leave unchanged)
WORKSPACE="${WORKSPACE:-/opt/claude-workspace}"    # trusted working directory for the agent
CAPACITY="${CAPACITY:-1}"                          # max concurrent remote sessions (1 = exactly one)
PERMISSION_MODE="${PERMISSION_MODE:-default}"      # default = Claude asks before each action (recommended)
ADMIN_MODE="${ADMIN_MODE:-no}"                     # "yes" = passwordless sudo + sandbox lifted (full host admin)
HEALTH_INTERVAL="${HEALTH_INTERVAL:-3min}"         # how often the healthcheck runs

SVC_HOME="/home/${SVC_USER}"
CLI="${SVC_HOME}/.local/bin/claude"
SERVICE_NAME="claude-remote"
HEALTH_NAME="claude-remote-health"
HEALTHCHECK_BIN="/usr/local/bin/claude-remote-healthcheck"
DEFAULTS_FILE="/etc/default/claude-remote"
SUDOERS_FILE="/etc/sudoers.d/claude-remote-admin"
DEST_CONFIG="${SVC_HOME}/.claude.json"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
c_info()  { printf '\033[1;34m[*]\033[0m %s\n' "$*"; }
c_ok()    { printf '\033[1;32m[+]\033[0m %s\n' "$*"; }
c_warn()  { printf '\033[1;33m[!]\033[0m %s\n' "$*"; }
c_err()   { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; }
die()     { c_err "$*"; exit 1; }

[[ $EUID -eq 0 ]] || die "Please run as root (sudo bash $0)."
command -v systemctl >/dev/null || die "systemd (systemctl) not found."
command -v curl >/dev/null      || die "curl is required: apt install -y curl"
command -v python3 >/dev/null   || c_warn "python3 not found - headless flags/account migration will be skipped."

# ---------------------------------------------------------------------------
# 0) Hostname (= environment name in the app)
# ---------------------------------------------------------------------------
if [[ -n "$SVC_HOSTNAME" && "$(hostname)" != "$SVC_HOSTNAME" ]]; then
  c_info "Setting hostname -> '$SVC_HOSTNAME' (environment name in the app) ..."
  hostnamectl set-hostname "$SVC_HOSTNAME" || c_warn "Could not set hostname."
  # keep /etc/hosts resolvable to avoid sudo warnings
  if ! getent hosts "$SVC_HOSTNAME" >/dev/null; then
    printf '127.0.1.1 %s\n' "$SVC_HOSTNAME" >> /etc/hosts
  fi
  c_ok "Hostname set."
fi

# ---------------------------------------------------------------------------
# 1) Service user
# ---------------------------------------------------------------------------
if id "$SVC_USER" &>/dev/null; then
  c_info "User '$SVC_USER' already exists."
else
  c_info "Creating user '$SVC_USER' ..."
  useradd --create-home --home-dir "$SVC_HOME" --shell /bin/bash "$SVC_USER"
  passwd -l "$SVC_USER" >/dev/null   # lock password login (reachable only via runuser/sudo)
  c_ok "User '$SVC_USER' created (password login locked)."
fi

# ---------------------------------------------------------------------------
# 2) Install Claude CLI as the service user
# ---------------------------------------------------------------------------
if [[ -x "$CLI" ]]; then
  c_info "Claude CLI already present: $CLI"
else
  c_info "Installing Claude Code (native installer) as '$SVC_USER' ..."
  runuser -l "$SVC_USER" -c 'curl -fsSL https://claude.ai/install.sh | bash' \
    || die "CLI install failed. (Raspberry Pi: a 64-bit OS is required.)"
  [[ -x "$CLI" ]] || die "CLI not found at $CLI after install."
  c_ok "Claude CLI installed: $CLI"
fi

# ---------------------------------------------------------------------------
# 3) Trusted workspace
# ---------------------------------------------------------------------------
c_info "Setting up workspace: $WORKSPACE"
install -d -m 750 -o "$SVC_USER" -g "$SVC_USER" "$WORKSPACE"
install -d -m 700 -o "$SVC_USER" -g "$SVC_USER" "${SVC_HOME}/.claude"

# ---------------------------------------------------------------------------
# 4) ADMIN MODE: passwordless sudo for the service user
#    The sandbox in the unit (step 6) is also lifted when ADMIN_MODE=yes, because
#    NoNewPrivileges/ProtectSystem would otherwise block sudo and make /etc read-only.
# ---------------------------------------------------------------------------
if [[ "$ADMIN_MODE" == "yes" ]]; then
  c_warn "ADMIN_MODE=yes -> '$SVC_USER' will get passwordless sudo (full host admin)."
  c_warn "Your safety net is per-action approval (PERMISSION_MODE=$PERMISSION_MODE)."
  printf '%s ALL=(ALL) NOPASSWD: ALL\n' "$SVC_USER" > "$SUDOERS_FILE"
  chmod 440 "$SUDOERS_FILE"
  if visudo -c -f "$SUDOERS_FILE" >/dev/null; then
    c_ok "sudoers installed and validated: $SUDOERS_FILE"
  else
    rm -f "$SUDOERS_FILE"; die "sudoers syntax invalid - removed for safety."
  fi
else
  [[ -f "$SUDOERS_FILE" ]] && { rm -f "$SUDOERS_FILE"; c_info "Removed previous admin sudoers (ADMIN_MODE!=yes)."; }
fi

# ---------------------------------------------------------------------------
# 5) Interactive login as the SERVICE USER (its own token - the robust way)
#    Do NOT copy credentials from another user: shared OAuth refresh tokens rotate and
#    invalidate each other (recurring 401s). A dedicated login decouples them.
# ---------------------------------------------------------------------------
if runuser -l "$SVC_USER" -c "$CLI auth status" 2>/dev/null | grep -q '"loggedIn": *true'; then
  c_info "'$SVC_USER' is already logged in."
elif [[ -t 0 && -t 1 ]]; then
  echo
  c_info "One-time login as '$SVC_USER' (its own account token):"
  echo   "      A URL/code will appear - sign in with your Claude account (needs Pro/Max/Team)."
  read -rp "      Ready? [Enter] to start the login ... " _ || true
  set +e; runuser -l "$SVC_USER" -c "$CLI auth login --claudeai"; set -e
  c_ok "Login step finished."
else
  c_warn "No TTY - run the login manually, then re-run this script:"
  echo   "      sudo runuser -l $SVC_USER -c '$CLI auth login --claudeai'"
fi

# ---------------------------------------------------------------------------
# 6) Headless flags that otherwise kill the service silently:
#    - remoteDialogSeen=true: else remote-control asks "Enable Remote Control? (y/n)",
#      reads EOF under systemd (stdin=/dev/null), and exits 0 -> restart loop, no error.
#    - workspace trusted: else starting from an untrusted dir fails silently.
# ---------------------------------------------------------------------------
if command -v python3 >/dev/null; then
  c_info "Setting headless flags (remoteDialogSeen + workspace trust) ..."
  [[ -f "$DEST_CONFIG" ]] || { echo '{}' > "$DEST_CONFIG"; }
  DST_CFG="$DEST_CONFIG" WS="$WORKSPACE" python3 - <<'PY'
import json, os
p = os.environ['DST_CFG']
try: d = json.load(open(p))
except Exception: d = {}
d['remoteDialogSeen'] = True
proj = d.setdefault('projects', {}).setdefault(os.environ['WS'], {})
proj['hasTrustDialogAccepted'] = True
proj['hasCompletedProjectOnboarding'] = True
proj.setdefault('projectOnboardingSeenCount', 1)
json.dump(d, open(p, 'w'), indent=2)
PY
  chown "$SVC_USER:$SVC_USER" "$DEST_CONFIG"; chmod 600 "$DEST_CONFIG"
  c_ok "Headless flags set."
fi

# ---------------------------------------------------------------------------
# 7) systemd unit
# ---------------------------------------------------------------------------
if [[ "$ADMIN_MODE" == "yes" ]]; then
  HARDENING="# --- ADMIN MODE: sandbox hardening intentionally OMITTED ---
# '$SVC_USER' has passwordless sudo and is meant to administer the host. NoNewPrivileges/
# ProtectSystem/ProtectKernel*/PrivateDevices would block sudo or make /etc read-only.
# Protection against mistakes/prompt-injection comes from per-action approval instead."
else
  HARDENING="# --- Hardening (sandbox: protect the host, keep the agent useful) ---
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictSUIDSGID=true
RestrictRealtime=true
LockPersonality=true
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6 AF_NETLINK
PrivateDevices=true
ProtectClock=true
ProtectHostname=true
ProtectKernelLogs=true
ProtectProc=invisible
SystemCallArchitectures=native"
fi

c_info "Writing /etc/systemd/system/${SERVICE_NAME}.service ..."
cat > "/etc/systemd/system/${SERVICE_NAME}.service" <<EOF
[Unit]
Description=Claude Code Remote Control (headless bridge)
After=network-online.target
Wants=network-online.target
# Don't restart forever on broken credentials: after 20 restarts in 10min -> failed
StartLimitIntervalSec=600
StartLimitBurst=20

[Service]
Type=simple
User=${SVC_USER}
Group=${SVC_USER}
WorkingDirectory=${WORKSPACE}

# systemd does not set \$HOME/\$PATH itself
Environment=HOME=${SVC_HOME}
Environment=PATH=${SVC_HOME}/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
# TERM=dumb -> headless, no TUI redraw flooding the journal (~430k lines/day otherwise)
Environment=TERM=dumb

# --capacity: max concurrent sessions (1 = exactly one). Pre-create (default) writes
#   bridge-pointer.json -> the environment ID stays STABLE across restarts/reboots.
# --permission-mode default: Claude asks before each action -> you approve in the app.
ExecStart=${CLI} remote-control --capacity ${CAPACITY} --permission-mode ${PERMISSION_MODE}
Restart=always
RestartSec=10

# Even with TERM=dumb some startup output hits stdout -> discard, keep journal clean
StandardOutput=null
StandardError=journal

${HARDENING}

# --- Resource limits (protect the host from runaway; scale to RAM) ---
MemoryHigh=80%
MemoryMax=95%
TasksMax=4096

[Install]
WantedBy=multi-user.target
EOF
c_ok "Unit written (ADMIN_MODE=${ADMIN_MODE})."

# Optional defaults file (push URL for the healthcheck)
if [[ ! -f "$DEFAULTS_FILE" ]]; then
  cat > "$DEFAULTS_FILE" <<'EOF'
# Optional: ntfy.sh / webhook URL for a push alert when the service dies.
# Example: CLAUDE_REMOTE_NTFY_URL="https://ntfy.sh/your-secret-topic"
CLAUDE_REMOTE_NTFY_URL=""
EOF
  chmod 600 "$DEFAULTS_FILE"
  c_ok "Defaults file created: $DEFAULTS_FILE"
fi

# ---------------------------------------------------------------------------
# 8) Healthcheck script + timer
# ---------------------------------------------------------------------------
c_info "Writing healthcheck: $HEALTHCHECK_BIN ..."
cat > "$HEALTHCHECK_BIN" <<'EOF'
#!/usr/bin/env bash
# Healthcheck for claude-remote.
#  - failed via start-limit-hit (broken creds) -> notify ONCE, no restart loop.
#  - not active                                -> notify + restart.
#  - active but no outbound 443 for N checks    -> notify + restart.
# A single missed poll never triggers a restart (would kill live sessions).
set -uo pipefail

SERVICE="claude-remote.service"
STATE="/run/claude-remote-health.fails"
MAX_FAILS=3
DEFAULTS="/etc/default/claude-remote"
[[ -f "$DEFAULTS" ]] && . "$DEFAULTS"
NTFY_URL="${CLAUDE_REMOTE_NTFY_URL:-}"

notify() {
  local msg="$1"
  logger -t claude-remote-health -- "$msg"
  [[ -n "$NTFY_URL" ]] && curl -fsS -m 10 -H "Title: claude-remote" -d "$msg" "$NTFY_URL" >/dev/null 2>&1 || true
}

# 0) failed because of too many restarts (usually expired/broken credentials):
#    notify once and stop, instead of a pointless 3-minute restart loop.
if [[ "$(systemctl show -p Result --value "$SERVICE" 2>/dev/null)" == "start-limit-hit" ]]; then
  if [[ ! -f "$STATE.notified" ]]; then
    notify "$(hostname): claude-remote FAILED (start-limit) - likely login expired. No auto-restart; check 'runuser -l claude -c \"claude auth status\"' + 'systemctl reset-failed claude-remote'."
    : > "$STATE.notified"
  fi
  rm -f "$STATE"; exit 0
fi
rm -f "$STATE.notified"

# 1) service must be active
if ! systemctl is-active --quiet "$SERVICE"; then
  notify "$(hostname): claude-remote is $(systemctl is-active "$SERVICE") - restarting."
  systemctl restart "$SERVICE" || notify "$(hostname): restart of claude-remote FAILED."
  rm -f "$STATE"; exit 0
fi

# 2) active: is there an outbound HTTPS connection (bridge -> Anthropic)?
established=0
if ss -tn state established 2>/dev/null | awk '{print $4}' | grep -qE ':443$'; then
  ss -tnp 2>/dev/null | grep -qE 'claude' && established=1
fi
if [[ "$established" -eq 1 ]]; then rm -f "$STATE"; exit 0; fi

fails=0; [[ -f "$STATE" ]] && fails=$(cat "$STATE" 2>/dev/null || echo 0)
fails=$(( fails + 1 )); echo "$fails" > "$STATE"
if (( fails >= MAX_FAILS )); then
  notify "$(hostname): claude-remote without outbound 443 for $fails checks - restarting."
  systemctl restart "$SERVICE" || notify "$(hostname): restart of claude-remote FAILED."
  rm -f "$STATE"
fi
EOF
chmod 755 "$HEALTHCHECK_BIN"
c_ok "Healthcheck written."

cat > "/etc/systemd/system/${HEALTH_NAME}.service" <<EOF
[Unit]
Description=Healthcheck for claude-remote
After=${SERVICE_NAME}.service

[Service]
Type=oneshot
ExecStart=${HEALTHCHECK_BIN}
EOF

cat > "/etc/systemd/system/${HEALTH_NAME}.timer" <<EOF
[Unit]
Description=Healthcheck timer for claude-remote

[Timer]
OnBootSec=2min
OnUnitActiveSec=${HEALTH_INTERVAL}
AccuracySec=30s

[Install]
WantedBy=timers.target
EOF
c_ok "Healthcheck service + timer written."

# ---------------------------------------------------------------------------
# 9) Enable + start + verify
# ---------------------------------------------------------------------------
systemctl daemon-reload
c_info "Enabling and starting service + healthcheck timer ..."
systemctl enable --now "${SERVICE_NAME}.service"
systemctl enable --now "${HEALTH_NAME}.timer"
sleep 3

echo
c_info "Status:"
systemctl status "${SERVICE_NAME}.service" --no-pager -l | sed 's/^/    /' | head -12 || true

echo
if ss -tnp state established 2>/dev/null | grep -qE ':443'; then
  c_ok "Outbound HTTPS is up. The bridge should appear in the app."
else
  c_warn "No 443 connection yet. Check: sudo journalctl -u ${SERVICE_NAME} -f"
fi

echo
c_ok "Done."
echo
echo "Next steps:"
echo "  - Open the Claude mobile app / claude.ai/code (same account) and pick environment '$(hostname)'."
echo "  - Optional push alerts: set CLAUDE_REMOTE_NTFY_URL in $DEFAULTS_FILE."
[[ "$ADMIN_MODE" == "yes" ]] && echo "  - ADMIN MODE is ON: Claude can run sudo. You approve each action in the app."
echo
echo "Handy:"
echo "  sudo systemctl status ${SERVICE_NAME}"
echo "  sudo journalctl -u ${SERVICE_NAME} -f"
echo "  systemctl list-timers ${HEALTH_NAME}.timer"
