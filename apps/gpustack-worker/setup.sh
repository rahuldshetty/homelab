#!/usr/bin/env bash
# Pre-install setup for the GPUStack worker, run by
# `stack.sh install gpustack-worker`.
#
#   apps/gpustack-worker/setup.sh           apply
#   apps/gpustack-worker/setup.sh --check   verify only, change nothing
#
# Creates the two bind-mounted directories with CoW off and renders worker.env
# (gitignored, token inside, mode 600) from .env:
#
#   GPUSTACK_WORKER_TOKEN   required; UI -> Clusters -> Add Worker -> --token
#   GPUSTACK_WORKER_IP      optional; defaults to the first `tailscale ip -4`
#   GPUSTACK_WORKER_NAME    optional; defaults to the short hostname
#   GPUSTACK_SERVER_URL     optional; defaults to https://<tailnet name>:8443
#
# Both dirs are mounted at their own host paths so paths GPUStack passes to
# Podman for model containers exist on the host unchanged.

set -euo pipefail

APP_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${APP_DIR}/../.." && pwd)"
DOTENV="${REPO_ROOT}/.env"
GENERATED="${APP_DIR}/worker.env"
USER_HOME="$(getent passwd "$(id -un)" | cut -d: -f6)"
APPDATA="${USER_HOME}/media/appdata/gpustack-worker"
MODELS="${USER_HOME}/media/models/gpustack-worker"
# Host side of the worker's /var/run/cdi (see the unit). Host Podman resolves
# amd.com/gpu there when GPUStack asks it to create a model container.
CDI_DIR="${USER_HOME}/.local/share/gpustack-worker/cdi"
CDI_CONF="${XDG_CONFIG_HOME:-${USER_HOME}/.config}/containers/containers.conf.d/90-gpustack-cdi.conf"
RUNTIME_CONF="${XDG_CONFIG_HOME:-${USER_HOME}/.config}/containers/containers.conf.d/91-gpustack-oci-runtime.conf"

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

# --- nocow directories ------------------------------------------------------

nocow_dir() {
  local dir="$1" fstype

  if [[ -d "$dir" ]]; then
    ok "directory ${dir}"
  elif (( CHECK_ONLY )); then
    bad "missing directory ${dir} -- run: scripts/stack.sh setup gpustack-worker"
    failed=1
    return 0
  else
    mkdir -p "$dir"
    did "created ${dir}"
    changed=$((changed + 1))
  fi

  fstype="$(findmnt -no FSTYPE --target "$dir" 2>/dev/null || true)"
  if [[ "$fstype" != 'btrfs' ]]; then
    note "${dir} is on ${fstype:-an unknown filesystem}: no CoW to disable"
    return 0
  fi

  if lsattr -d "$dir" 2>/dev/null | grep -q 'C'; then
    ok "nocow on ${dir}"
  elif (( CHECK_ONLY )); then
    bad "nocow missing on ${dir} -- run: scripts/stack.sh setup gpustack-worker"
    if find "$dir" -mindepth 1 -print -quit 2>/dev/null | grep -q .; then
      note 'directory already holds data; chattr cannot fix existing files'
    fi
    failed=1
  elif find "$dir" -mindepth 1 -print -quit 2>/dev/null | grep -q .; then
    bad "nocow missing on ${dir} and it is not empty"
    note "existing files keep CoW; move them out, 'chattr +C ${dir}', move them back"
    failed=1
  else
    chattr +C "$dir"
    did "chattr +C ${dir}"
    changed=$((changed + 1))
  fi
}

nocow_dir "$APPDATA"
nocow_dir "$MODELS"

# --- CDI specs for model containers -----------------------------------------

# `--runtime amd` on Docker injects devices for every container; Podman has no
# such runtime. GPUStack's Podman deployer requests CDI devices instead, so the
# generated spec must be visible to the host Podman service, whose search path
# is configured in a user drop-in.
if [[ -d "$CDI_DIR" ]]; then
  ok "directory ${CDI_DIR}"
elif (( CHECK_ONLY )); then
  bad "missing directory ${CDI_DIR} -- run: scripts/stack.sh setup gpustack-worker"
  failed=1
else
  mkdir -p "$CDI_DIR"
  did "created ${CDI_DIR}"
  changed=$((changed + 1))
fi

cdi_rendered="[engine]
cdi_spec_dirs = [\"/etc/cdi\", \"/var/run/cdi\", \"${CDI_DIR}\"]"
cdi_conf_changed=0
if [[ -f "$CDI_CONF" ]] && [[ "$(cat "$CDI_CONF")" == "$cdi_rendered" ]]; then
  ok "${CDI_CONF#"${USER_HOME}"/} up to date"
elif (( CHECK_ONLY )); then
  bad "${CDI_CONF#"${USER_HOME}"/} is missing or stale -- run: scripts/stack.sh setup gpustack-worker"
  failed=1
else
  mkdir -p "$(dirname "$CDI_CONF")"
  tmp="$(mktemp "${CDI_CONF}.XXXXXX")"
  printf '%s\n' "$cdi_rendered" > "$tmp"
  mv "$tmp" "$CDI_CONF"
  did "rendered ${CDI_CONF#"${USER_HOME}"/}"
  cdi_conf_changed=1
  changed=$((changed + 1))
fi
if (( cdi_conf_changed )); then
  note 'restart the Podman API for the new cdi_spec_dirs, then Traefik for its socket:'
  note "  systemctl --user restart podman.socket && scripts/stack.sh restart traefik.service"
fi

# Podman 6 reports HostConfig.Runtime as "oci" for containers created with its
# default runtime, and gpustack-runtime's mirrored deployment copies that into
# model containers. Podman rejects the unknown runtime name, so define "oci" as
# an alias of the host crun runtime.
runtime_rendered='[engine.runtimes]
oci = ["/usr/bin/crun"]'
runtime_conf_changed=0
if [[ -f "$RUNTIME_CONF" ]] && [[ "$(cat "$RUNTIME_CONF")" == "$runtime_rendered" ]]; then
  ok "${RUNTIME_CONF#"${USER_HOME}"/} up to date"
elif (( CHECK_ONLY )); then
  bad "${RUNTIME_CONF#"${USER_HOME}"/} is missing or stale -- run: scripts/stack.sh setup gpustack-worker"
  failed=1
else
  mkdir -p "$(dirname "$RUNTIME_CONF")"
  tmp="$(mktemp "${RUNTIME_CONF}.XXXXXX")"
  printf '%s\n' "$runtime_rendered" > "$tmp"
  mv "$tmp" "$RUNTIME_CONF"
  did "rendered ${RUNTIME_CONF#"${USER_HOME}"/}"
  runtime_conf_changed=1
  changed=$((changed + 1))
fi
if (( runtime_conf_changed )); then
  note 'restart the Podman API to load the oci runtime alias:'
  note '  systemctl --user restart podman.service'
fi

# --- runtime helper images --------------------------------------------------

# gpustack-runtime 0.2.7.post2 calls APIClient.pull(), which podman-py 5.6.0
# no longer exposes, so its fallback pull fails with AttributeError. Pre-pull
# the tiny pause/health images through host Podman; the worker sees the same
# store through podman.sock. Inference engine images must also be pre-pulled
# (see README).
for img in docker.io/gpustack/runtime:pause docker.io/gpustack/runtime:health; do
  short="${img#docker.io/}"
  if podman image exists "$img" >/dev/null 2>&1; then
    ok "image ${short}"
  elif (( CHECK_ONLY )); then
    bad "missing image ${short} -- run: podman pull ${img}"
    failed=1
  else
    if podman pull "$img" >/dev/null; then
      did "pulled ${short}"
      changed=$((changed + 1))
    else
      bad "failed to pull ${short}"
      failed=1
    fi
  fi
done

# --- tailnet name -----------------------------------------------------------

domain=""
if [[ -z "${GPUSTACK_SERVER_URL:-}" ]]; then
  domain="${TAILNET_DOMAIN:-}"
  if [[ -z "$domain" ]] && command -v tailscale >/dev/null 2>&1 \
     && command -v jq >/dev/null 2>&1; then
    domain="$(tailscale status --json 2>/dev/null | jq -r '.Self.DNSName // empty' | sed 's/\.$//' || true)"
  fi
  if [[ -z "$domain" ]]; then
    bad 'cannot derive the server URL: no GPUSTACK_SERVER_URL, TAILNET_DOMAIN or tailnet name'
    note 'set GPUSTACK_SERVER_URL=https://host.tailnet.ts.net:8443 in .env'
    failed=1
  elif [[ "$domain" != *.ts.net ]]; then
    bad "tailnet name ${domain} is not a *.ts.net name"
    failed=1
  else
    ok "tailnet name detected: ${domain}"
  fi
fi

server_url="${GPUSTACK_SERVER_URL:-${domain:+https://${domain}:8443}}"

# --- registration token -----------------------------------------------------

token="${GPUSTACK_WORKER_TOKEN:-}"
if [[ -z "$token" ]]; then
  bad 'GPUSTACK_WORKER_TOKEN is empty'
  note 'UI -> Clusters -> Add Worker -> copy the --token value into .env, then re-run'
  failed=1
fi

worker_name="${GPUSTACK_WORKER_NAME:-$(hostname -s)}"

# Pin the interface, not the address: a Tailscale address can change (node
# removed and re-added, tailnet reset), while tailscale0 does not, and GPUStack
# re-detects the address from the interface at each start. GPUSTACK_WORKER_IP
# stays available as an explicit override for a fixed address.
worker_ip="${GPUSTACK_WORKER_IP:-}"
worker_ifname="${GPUSTACK_WORKER_IFNAME:-tailscale0}"
if [[ -n "$worker_ip" ]]; then
  note "pinning worker IP ${worker_ip}: update .env if the address changes"
elif [[ ! -e "/sys/class/net/${worker_ifname}" ]]; then
  note "interface ${worker_ifname} not found: GPUStack will auto-detect one"
  worker_ifname=""
fi

# --- render -----------------------------------------------------------------

if (( failed )); then
  note "leaving ${GENERATED#"${REPO_ROOT}"/} untouched"
else
  rendered="$(
    printf 'GPUSTACK_SERVER_URL=%s\n' "$server_url"
    printf 'GPUSTACK_TOKEN=%s\n' "$token"
    printf 'GPUSTACK_WORKER_NAME=%s\n' "$worker_name"
    [[ -n "$worker_ip" ]] && printf 'GPUSTACK_WORKER_IP=%s\n' "$worker_ip"
    [[ -n "$worker_ifname" ]] && printf 'GPUSTACK_WORKER_IFNAME=%s\n' "$worker_ifname"
    printf 'GPUSTACK_DATA_DIR=%s\n' "$APPDATA"
    printf 'GPUSTACK_CACHE_DIR=%s\n' "$MODELS"
  )"
  if [[ -f "$GENERATED" ]] && [[ "$(cat "$GENERATED")" == "$rendered" ]]; then
    ok "${GENERATED#"${REPO_ROOT}"/} up to date"
    [[ "$(stat -c %a "$GENERATED")" == '600' ]] || {
      bad "${GENERATED#"${REPO_ROOT}"/} mode is not 600"
      failed=1
    }
  elif (( CHECK_ONLY )); then
    bad "${GENERATED#"${REPO_ROOT}"/} is missing or stale -- run: scripts/stack.sh setup gpustack-worker"
    failed=1
  else
    tmp="$(mktemp "${GENERATED}.XXXXXX")"
    printf '%s\n' "$rendered" > "$tmp"
    chmod 600 "$tmp"
    mv "$tmp" "$GENERATED"
    did "rendered ${GENERATED#"${REPO_ROOT}"/} (mode 600)"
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
  note "worker ${worker_name} -> ${server_url:-<server URL missing>}"
fi
