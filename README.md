# minipc

A small rootless Podman + Quadlet stack behind Traefik, reachable over Tailscale
only. Apps live in `apps/<name>/` (a `.container` or host `.service` unit plus
an optional `setup.sh`); shared Podman networks live in `apps/networks/`.
`scripts/stack.sh` deploys both as systemd user services.

<!-- Replace with a real screenshot: docs/glance.png -->
![Glance dashboard](docs/glance.png)

## Prerequisites

- Podman
- Tailscale up, with HTTPS enabled for the tailnet
  (`sudo tailscale set --operator=$USER`)
- `jq`, and `net.ipv4.ip_unprivileged_port_start=80` for rootless `:80`/`:443`

## Setup

```sh
scripts/bootstrap.sh        # repo skeleton, linger, podman socket, firewall
cp .env.sample .env         # fill in the keys you need (keep it empty for now)
scripts/stack.sh install    # run app setups, link units, start everything
scripts/stack.sh check      # verify prerequisites, setup and installed state
```

## Management

```sh
scripts/stack.sh status [app]         # unit/container state, routers, probes
scripts/stack.sh logs [unit]          # follow the journal
scripts/stack.sh restart [app|unit]
scripts/stack.sh stop [app]
scripts/stack.sh setup [app]          # re-run an app's pre-install steps
scripts/stack.sh uninstall [app] [--purge]
```

Networks under `apps/networks/` are managed like any app (`scripts/stack.sh
install networks`, `status networks`). Stopping one stops its dependent
containers; restarting one restarts them.

Traefik terminates TLS and routes by path; its dashboard is at `/traefik/`, the
Glance dashboard at `/`. The tailnet name is detected from Tailscale, not
hardcoded.

## Samba (host-level)

`apps/samba/` shares `~/media/downloads` and the Steam library
(`~/.local/share/Steam/steamapps`) read-only over SMB, authenticated as
the local user and backed by the distro's own `smb.service` plus the stock
`samba_export_all_ro` SELinux boolean. It is neither a container nor a user
service, so `scripts/stack.sh` does not manage it. Apply it directly:

```sh
apps/samba/setup.sh --check   # verify, change nothing
apps/samba/setup.sh           # needs root
```

See `apps/samba/README.md` for the SELinux caveat.

## SD WebUI (host-level)

`apps/sd-webui/` runs the Forge Neo WebUI from
`~/Documents/sd-webui-forge-neo/webui-user.sh` on `127.0.0.1:7860` via a
systemd user unit and exposes it on the tailnet with Tailscale Serve on `:8445`
(linked from Glance). See `apps/sd-webui/README.md`.

## Cockpit (host-level)

`apps/cockpit/` configures Bazzite's stock rootful Cockpit container on
`127.0.0.1:9090` (loopback only), enables localhost-only SSH password auth for
its host login, and exposes it on the tailnet with Tailscale Serve on `:8446`
(linked from Glance). Because it is a rootful system service, `scripts/stack.sh`
does not manage it; apply it directly:

```sh
apps/cockpit/setup.sh --check   # verify, change nothing
apps/cockpit/setup.sh           # prompts for sudo
```

See `apps/cockpit/README.md`.
