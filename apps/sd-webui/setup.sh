#!/usr/bin/env bash
# Pre-install setup for SD WebUI (Forge Neo), run by `stack.sh install sd-webui`.
#
#   apps/sd-webui/setup.sh           apply
#   apps/sd-webui/setup.sh --check   verify only, change nothing
#
# The app runs on the host, not in a container; stack.sh links and starts
# sd-webui.service. This script registers Tailscale Serve HTTPS on :8445
# forwarding to http://127.0.0.1:7860 -- the same host-service pattern ComfyUI
# uses on :8444.

set -euo pipefail

APP_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${APP_DIR}/../.." && pwd)"
DOTENV="${REPO_ROOT}/.env"
PROJECT_DIR="${HOME}/Documents/sd-webui-forge-neo"
LOCAL_PORT=7860
HTTPS_PORT=8445

# stack.sh already loads .env; this allows running the script directly.
if [[ -f "$DOTENV" ]]; then
  set -a
  . "$DOTENV"
  set +a
fi

CHECK_ONLY=0
[[ "${1:-}" == '--check' ]] && CHECK_ONLY=1

changed=0
failed=0
ok()   { printf '%-9s %s\n' 'ok'      "$*"; }
bad()  { printf '%-9s %s\n' 'FAIL'    "$*"; }
did()  { printf '%-9s %s\n' 'applied' "$*"; }
note() { printf '%-9s %s\n' 'info'    "$*"; }

# --- project ----------------------------------------------------------------

if [[ -x "${PROJECT_DIR}/webui-user.sh" && -x "${PROJECT_DIR}/venv/bin/python" ]]; then
  ok "project ${PROJECT_DIR}"
else
  bad "missing ${PROJECT_DIR}/webui-user.sh or venv/bin/python"
  note 'the service unit starts webui-user.sh from this directory'
  failed=1
fi

# --- tailnet name -----------------------------------------------------------

domain="${TAILNET_DOMAIN:-}"

if [[ -n "$domain" ]]; then
  ok "TAILNET_DOMAIN=${domain}"
elif ! command -v jq >/dev/null 2>&1; then
  bad 'jq not found: needed to read `tailscale status --json`'
  note 'install jq, or pin the name with TAILNET_DOMAIN=host.tailnet.ts.net in .env'
  failed=1
elif ! command -v tailscale >/dev/null 2>&1; then
  bad 'no tailscale binary and no TAILNET_DOMAIN in .env'
  note 'install/start tailscale, or pin the name with TAILNET_DOMAIN=host.tailnet.ts.net in .env'
  failed=1
else
  domain="$(tailscale status --json 2>/dev/null | jq -r '.Self.DNSName // empty' | sed 's/\.$//' || true)"
  if [[ -n "$domain" ]]; then
    ok "tailnet name detected: ${domain}"
  else
    bad 'tailscale reported no Self.DNSName (logged out?)'
    note 'or pin the name with TAILNET_DOMAIN=host.tailnet.ts.net in .env'
    failed=1
  fi
fi

if [[ -n "$domain" && "$domain" != *.ts.net ]]; then
  bad "tailnet name ${domain} is not a *.ts.net name"
  failed=1
fi

# --- tailscale serve --------------------------------------------------------

want="http://127.0.0.1:${LOCAL_PORT}"

if ! command -v tailscale >/dev/null 2>&1; then
  bad 'tailscale not found'
  failed=1
else
  state="$(tailscale status --json 2>/dev/null | jq -r '.BackendState // empty' 2>/dev/null || true)"
  proxy="$(tailscale serve status --json 2>/dev/null \
    | jq -r --arg key "${domain:-none}:${HTTPS_PORT}" '.Web[$key].Handlers["/"].Proxy // empty' 2>/dev/null || true)"

  if [[ "$proxy" == "$want" ]]; then
    ok "tailscale serve https :${HTTPS_PORT} -> ${want}"
  elif (( failed )); then
    note 'skipping tailscale serve registration until the errors above are fixed'
  elif (( CHECK_ONLY )); then
    bad "tailscale serve https :${HTTPS_PORT} -> ${want} not configured -- run: scripts/stack.sh setup sd-webui"
    failed=1
  elif [[ "$state" != 'Running' ]]; then
    bad "tailscale is not running (state: ${state:-unknown})"
    failed=1
  else
    tailscale serve --bg --https="${HTTPS_PORT}" "${want}"
    did "tailscale serve https :${HTTPS_PORT} -> ${want}"
    changed=$((changed + 1))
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
  note "app: https://${domain:-<tailnet>}:${HTTPS_PORT}/"
fi
