#!/usr/bin/env bash
# Pre-install setup for GPUStack, run by `stack.sh install gpustack`.
#
#   apps/gpustack/setup.sh           apply
#   apps/gpustack/setup.sh --check   verify only, change nothing
#
# Creates the two bind-mounted directories with CoW off: server state (embedded
# PostgreSQL, config) and the model cache. nocow is fixed at inode creation, so
# it must be set before GPUStack writes the database or downloads a model.
# Also checks the firewall for the :8443 Traefik entrypoint the router labels
# publish on.

set -euo pipefail

APPDATA="${HOME}/media/appdata/gpustack"
MODELS="${HOME}/media/models/gpustack"
# Must match the `gpustack` entrypoint in apps/traefik/config/traefik.yml.
PORT=8443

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
    bad "missing directory ${dir} -- run: scripts/stack.sh setup gpustack"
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
    bad "nocow missing on ${dir} -- run: scripts/stack.sh setup gpustack"
    if find "$dir" -mindepth 1 -print -quit 2>/dev/null | grep -q .; then
      note 'directory already holds data; chattr cannot fix existing files'
    fi
    failed=1
  elif find "$dir" -mindepth 1 -print -quit 2>/dev/null | grep -q .; then
    # chattr +C only affects inodes created after it is set.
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

# --- firewall ---------------------------------------------------------------

# Traefik publishes :8443; Fedora's default zone already opens 1025-65535, but
# a stricter zone would silently drop the UI.
if ! command -v firewall-cmd >/dev/null 2>&1 || ! systemctl is-active --quiet firewalld; then
  note 'firewalld not running: nothing to allow for the GPUStack entrypoint'
elif firewall-cmd --quiet --query-port="${PORT}/tcp"; then
  ok "${PORT}/tcp allowed in zone $(firewall-cmd --get-default-zone)"
else
  bad "${PORT}/tcp blocked in zone $(firewall-cmd --get-default-zone)"
  note 'the UI needs it; open once as root:'
  note "  sudo firewall-cmd --permanent --add-port=${PORT}/tcp && sudo firewall-cmd --reload"
  failed=1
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
  note 'first login: admin / podman exec gpustack cat /var/lib/gpustack/initial_admin_password'
fi
