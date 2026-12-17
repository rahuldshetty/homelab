#!/usr/bin/env bash
# Install/configure Cockpit on the minipc host, run as a host-level app:
#
#   apps/cockpit/setup.sh           apply (prompts for sudo)
#   apps/cockpit/setup.sh --check   verify only, change nothing
#
# Bazzite already ships Cockpit as a rootful Podman container (the stock
# `cockpit-container` Quadlet + oneshot `cockpit.service`, image
# quay.io/cockpit/ws). Because it needs host namespaces and rootful Podman it is
# a system-level app, not part of the rootless user stack like samba.
#
# What this script manages:
#   /etc/containers/systemd/cockpit-container.container  override: bind 127.0.0.1 only
#   /etc/cockpit/cockpit.conf                            tailnet Origin for :8446
#   /etc/ssh/sshd_config.d/01-cockpit-localhost.conf     localhost-only password auth
# plus sshd.service (Cockpit logs in over local SSH), cockpit.service, and the
# Tailscale Serve rule https://<tailnet>:8446 -> https+insecure://127.0.0.1:9090.

set -euo pipefail

APP_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${APP_DIR}/../.." && pwd)"
DOTENV="${REPO_ROOT}/.env"

CONF_TEMPLATE="${APP_DIR}/cockpit.conf.in"
QUADLET_TEMPLATE="${APP_DIR}/cockpit-container.container.in"
SSHD_DROPIN_SRC="${APP_DIR}/sshd-cockpit-localhost.conf"

CONF_DST="/etc/cockpit/cockpit.conf"
QUADLET_DST="/etc/containers/systemd/cockpit-container.container"
SSHD_DROPIN_DST="/etc/ssh/sshd_config.d/01-cockpit-localhost.conf"

# Must match the Glance bookmark URL and the tailnet Origin rendered in
# cockpit.conf.
HTTPS_PORT=8446
LOCAL_PORT=9090
WANT_PROXY="https+insecure://127.0.0.1:${LOCAL_PORT}"

CHECK_ONLY=0
[[ "${1:-}" == '--check' ]] && CHECK_ONLY=1

# Applying edits /etc, system systemd units and sshd; elevate once.
if (( ! CHECK_ONLY )) && (( EUID != 0 )); then
  exec sudo -- "$APP_DIR/setup.sh" "$@"
fi

# The share/app is owned by, and Tailscale Serve is run as, the invoking user;
# stay correct if launched as `sudo apps/cockpit/setup.sh`.
if (( EUID == 0 )) && [[ -n "${SUDO_USER:-}" && "${SUDO_USER:-}" != root ]]; then
  RUN_USER="$SUDO_USER"
else
  RUN_USER="$(id -un)"
fi

# stack.sh already loads .env; this allows running the script directly.
if [[ -f "$DOTENV" ]]; then
  set -a
  . "$DOTENV"
  set +a
fi

changed=0
failed=0
ok()   { printf '%-9s %s\n' 'ok'      "$*"; }
bad()  { printf '%-9s %s\n' 'FAIL'    "$*"; }
did()  { printf '%-9s %s\n' 'applied' "$*"; }
note() { printf '%-9s %s\n' 'info'    "$*"; }

run_as_user() {
  if (( EUID == 0 )) && [[ "$RUN_USER" != root ]]; then
    sudo -u "$RUN_USER" -- "$@"
  else
    "$@"
  fi
}

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

for f in "$CONF_TEMPLATE" "$QUADLET_TEMPLATE" "$SSHD_DROPIN_SRC"; do
  if [[ ! -f "$f" ]]; then
    bad "missing ${f#"${REPO_ROOT}"/}"
    failed=1
  fi
done

# --- host prerequisites -----------------------------------------------------

if [[ -f /usr/lib/systemd/system/cockpit.service ]]; then
  ok 'stock Bazzite cockpit.service present'
else
  bad 'stock Bazzite cockpit.service missing'
  note 'this app expects Bazzite/Universal Blue'"'"'s rootful cockpit-container setup'
  failed=1
fi

if command -v podman >/dev/null 2>&1; then
  ok 'podman present'
else
  bad 'podman not found'
  failed=1
fi

# --- tailnet name -----------------------------------------------------------

domain="${TAILNET_DOMAIN:-}"
domain_ok=1

if [[ -n "$domain" ]]; then
  ok "TAILNET_DOMAIN=${domain}"
elif ! command -v jq >/dev/null 2>&1; then
  bad 'jq not found: needed to read `tailscale status --json`'
  note 'install jq, or pin the name with TAILNET_DOMAIN=host.tailnet.ts.net in .env'
  failed=1
  domain_ok=0
elif ! command -v tailscale >/dev/null 2>&1; then
  bad 'no tailscale binary and no TAILNET_DOMAIN in .env'
  note 'install/start tailscale, or pin the name with TAILNET_DOMAIN=host.tailnet.ts.net in .env'
  failed=1
  domain_ok=0
else
  domain="$(tailscale status --json 2>/dev/null | jq -r '.Self.DNSName // empty' | sed 's/\.$//' || true)"
  if [[ -n "$domain" ]]; then
    ok "tailnet name detected: ${domain}"
  else
    bad 'tailscale reported no Self.DNSName (logged out?)'
    note 'or pin the name with TAILNET_DOMAIN=host.tailnet.ts.net in .env'
    failed=1
    domain_ok=0
  fi
fi

if [[ -n "$domain" && "$domain" != *.ts.net ]]; then
  bad "tailnet name ${domain} is not a *.ts.net name"
  failed=1
  domain_ok=0
fi

# --- cockpit.conf -----------------------------------------------------------

conf_changed=0
if (( domain_ok )) && [[ -f "$CONF_TEMPLATE" ]]; then
  sed "s|@TAILNET_DOMAIN@|${domain}|g" "$CONF_TEMPLATE" > "$TMP_DIR/cockpit.conf"
  if [[ -f "$CONF_DST" ]] && cmp -s "$TMP_DIR/cockpit.conf" "$CONF_DST"; then
    ok "config ${CONF_DST}"
  elif (( CHECK_ONLY )); then
    bad "${CONF_DST} missing or stale -- run: apps/cockpit/setup.sh"
    failed=1
  else
    if [[ -f "$CONF_DST" && ! -f "${CONF_DST}.orig" ]]; then
      cp -a "$CONF_DST" "${CONF_DST}.orig"
    fi
    install -D -m 0644 "$TMP_DIR/cockpit.conf" "$CONF_DST"
    did "installed ${CONF_DST}"
    changed=$((changed + 1))
    conf_changed=1
  fi
elif (( CHECK_ONLY )); then
  note "skipping ${CONF_DST} check until prerequisites above are satisfied"
else
  note "skipping ${CONF_DST}: no valid tailnet name"
fi

# --- rootful Quadlet override ----------------------------------------------

# The stock unit binds :9090 on every interface; keep Cockpit on loopback and
# expose it only through Tailscale Serve.
quadlet_changed=0
if [[ -f "$QUADLET_TEMPLATE" ]]; then
  if [[ -f "$QUADLET_DST" ]] && cmp -s "$QUADLET_TEMPLATE" "$QUADLET_DST"; then
    ok "config ${QUADLET_DST}"
  elif (( CHECK_ONLY )); then
    bad "${QUADLET_DST} missing or stale -- run: apps/cockpit/setup.sh"
    failed=1
  else
    install -D -m 0644 "$QUADLET_TEMPLATE" "$QUADLET_DST"
    did "installed ${QUADLET_DST}"
    changed=$((changed + 1))
    quadlet_changed=1
  fi
fi

# --- sshd (Cockpit signs in over SSH to 127.0.0.1) -------------------------

sshd_changed=0
if [[ -f "$SSHD_DROPIN_SRC" ]]; then
  if [[ -f "$SSHD_DROPIN_DST" ]] && cmp -s "$SSHD_DROPIN_SRC" "$SSHD_DROPIN_DST"; then
    ok "config ${SSHD_DROPIN_DST}"
  elif (( CHECK_ONLY )); then
    bad "${SSHD_DROPIN_DST} missing or stale -- run: apps/cockpit/setup.sh"
    failed=1
  else
    install -D -m 0644 "$SSHD_DROPIN_SRC" "$SSHD_DROPIN_DST"
    did "installed ${SSHD_DROPIN_DST}"
    changed=$((changed + 1))
    sshd_changed=1
  fi
fi

sshd_valid=1
# sshd -t loads host keys; Bazzite has none until sshd-keygen.target runs.
if compgen -G '/etc/ssh/ssh_host_*_key' >/dev/null; then
  ok 'sshd host keys present'
elif (( CHECK_ONLY )); then
  bad 'sshd host keys missing -- run: apps/cockpit/setup.sh'
  failed=1
  sshd_valid=0
else
  if systemctl start sshd-keygen.target; then
    did 'generated sshd host keys'
    changed=$((changed + 1))
  else
    bad 'failed to generate sshd host keys (sshd-keygen.target)'
    failed=1
    sshd_valid=0
  fi
  if compgen -G '/etc/ssh/ssh_host_*_key' >/dev/null; then
    ok 'sshd host keys present'
  else
    bad 'sshd host keys still missing after sshd-keygen.target'
    failed=1
    sshd_valid=0
  fi
fi

if (( EUID == 0 && sshd_valid )); then
  if sshd_err="$(/usr/sbin/sshd -t 2>&1)"; then
    ok 'sshd config valid'
  else
    bad "sshd -t failed: ${sshd_err//$'\n'/ }"
    note 'check /etc/ssh/sshd_config.d/01-cockpit-localhost.conf'
    failed=1
    sshd_valid=0
  fi
elif (( EUID != 0 )); then
  note 'sshd -t skipped in check mode without root'
fi

sshd_enabled=0
sshd_active=0
if systemctl is-enabled --quiet sshd.service 2>/dev/null || \
   systemctl is-enabled --quiet sshd.socket 2>/dev/null; then
  sshd_enabled=1
fi
if systemctl is-active --quiet sshd.service 2>/dev/null || \
   systemctl is-active --quiet sshd.socket 2>/dev/null; then
  sshd_active=1
fi

if (( CHECK_ONLY )); then
  if (( sshd_enabled )); then ok 'sshd enabled'; else
    bad 'sshd not enabled -- run: apps/cockpit/setup.sh'
    failed=1
  fi
  if (( sshd_active )); then ok 'sshd active'; else
    bad 'sshd not active -- run: apps/cockpit/setup.sh'
    failed=1
  fi
elif (( sshd_valid )); then
  if (( sshd_changed )); then
    if systemctl is-active --quiet sshd.service 2>/dev/null; then
      systemctl restart sshd.service
      did 'restarted sshd.service'
    fi
    if systemctl is-active --quiet sshd.socket 2>/dev/null; then
      systemctl restart sshd.socket
      did 'restarted sshd.socket'
    fi
  fi

  if (( ! sshd_enabled )); then
    if systemctl is-enabled --quiet sshd.socket 2>/dev/null; then
      systemctl enable sshd.socket
      did 'enabled sshd.socket'
    else
      systemctl enable sshd.service
      did 'enabled sshd.service'
    fi
    changed=$((changed + 1))
  else
    ok 'sshd enabled'
  fi

  if (( ! sshd_active )); then
    if systemctl is-enabled --quiet sshd.socket 2>/dev/null; then
      systemctl start sshd.socket
      did 'started sshd.socket'
    else
      systemctl start sshd.service
      did 'started sshd.service'
    fi
    changed=$((changed + 1))
  else
    ok 'sshd active'
  fi
fi

if (( sshd_valid )); then
  if timeout 2 bash -c 'exec 3<>/dev/tcp/127.0.0.1/22' 2>/dev/null; then
    ok 'sshd listening on 127.0.0.1:22'
  else
    bad 'sshd not accepting connections on 127.0.0.1:22'
    failed=1
  fi
fi

# --- cockpit service --------------------------------------------------------

if (( CHECK_ONLY )); then
  if systemctl is-enabled --quiet cockpit.service 2>/dev/null; then
    ok 'cockpit.service enabled'
  else
    bad 'cockpit.service not enabled -- run: apps/cockpit/setup.sh'
    failed=1
  fi
  if systemctl is-active --quiet cockpit-container.service 2>/dev/null; then
    ok 'cockpit-container.service active'
  else
    bad 'cockpit-container.service inactive -- run: apps/cockpit/setup.sh'
    failed=1
  fi
  if systemctl is-active --quiet cockpit.service 2>/dev/null; then
    ok 'cockpit.service active'
  else
    bad 'cockpit.service inactive -- run: apps/cockpit/setup.sh'
    failed=1
  fi
else
  systemctl daemon-reload
  did 'systemctl daemon-reload'

  if ! systemctl is-enabled --quiet cockpit.service 2>/dev/null; then
    systemctl enable cockpit.service
    did 'enabled cockpit.service'
    changed=$((changed + 1))
  else
    ok 'cockpit.service enabled'
  fi

  if systemctl is-active --quiet cockpit-container.service 2>/dev/null; then
    if (( quadlet_changed || conf_changed )); then
      systemctl restart cockpit-container.service
      did 'restarted cockpit-container.service'
      changed=$((changed + 1))
    else
      ok 'cockpit-container.service active'
    fi
  else
    systemctl start cockpit-container.service
    did 'started cockpit-container.service'
    changed=$((changed + 1))
  fi

  if ! systemctl is-active --quiet cockpit.service 2>/dev/null; then
    systemctl start cockpit.service
    did 'started cockpit.service'
    changed=$((changed + 1))
  else
    ok 'cockpit.service active'
  fi
fi

probe_code=''
if (( CHECK_ONLY )); then
  probe_code="$(curl -sk -o /dev/null -w '%{http_code}' --max-time 5 \
    "https://127.0.0.1:${LOCAL_PORT}/ping" 2>/dev/null || true)"
  if [[ "$probe_code" == '200' ]]; then
    ok "Cockpit answers https://127.0.0.1:${LOCAL_PORT}/ping"
  else
    bad "Cockpit probe https://127.0.0.1:${LOCAL_PORT}/ping -> ${probe_code:-000} -- run: apps/cockpit/setup.sh"
    failed=1
  fi
else
  for _ in {1..30}; do
    probe_code="$(curl -sk -o /dev/null -w '%{http_code}' --max-time 3 \
      "https://127.0.0.1:${LOCAL_PORT}/ping" 2>/dev/null || true)"
    [[ "$probe_code" == '200' ]] && break
    sleep 0.5
  done
  if [[ "$probe_code" == '200' ]]; then
    ok "Cockpit answers https://127.0.0.1:${LOCAL_PORT}/ping"
  else
    bad "Cockpit did not answer on 127.0.0.1:${LOCAL_PORT} (got ${probe_code:-000})"
    note 'why: journalctl -u cockpit-container.service -n 50'
    failed=1
  fi
fi

# --- tailscale serve --------------------------------------------------------

if ! command -v tailscale >/dev/null 2>&1; then
  bad 'tailscale not found'
  failed=1
elif (( domain_ok )); then
  proxy="$(run_as_user tailscale serve status --json 2>/dev/null \
    | jq -r --arg key "${domain}:${HTTPS_PORT}" '.Web[$key].Handlers["/"].Proxy // empty' 2>/dev/null || true)"

  if [[ "$proxy" == "$WANT_PROXY" ]]; then
    ok "tailscale serve https :${HTTPS_PORT} -> ${WANT_PROXY}"
  elif (( CHECK_ONLY )); then
    bad "tailscale serve https :${HTTPS_PORT} -> ${WANT_PROXY} not configured -- run: apps/cockpit/setup.sh"
    failed=1
  elif (( failed )); then
    note 'skipping tailscale serve registration until the errors above are fixed'
  else
    state="$(run_as_user tailscale status --json 2>/dev/null \
      | jq -r '.BackendState // empty' 2>/dev/null || true)"
    if [[ "$state" != 'Running' ]]; then
      bad "tailscale is not running (state: ${state:-unknown})"
      failed=1
    else
      run_as_user tailscale serve --bg --https="${HTTPS_PORT}" "$WANT_PROXY"
      did "tailscale serve https :${HTTPS_PORT} -> ${WANT_PROXY}"
      changed=$((changed + 1))
    fi
  fi
fi

# --- summary ----------------------------------------------------------------

echo
if (( failed )); then
  bad 'setup incomplete'
  exit 1
fi

if (( CHECK_ONLY )); then
  ok 'setup satisfied'
else
  ok "setup complete (${changed} change(s))"
  note "app: https://${domain}:${HTTPS_PORT}/"
  note "login: system user ${RUN_USER} + password (Cockpit signs in over local SSH)"
fi
