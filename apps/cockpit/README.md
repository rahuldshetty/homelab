# Cockpit

Host-level admin UI for `minipc`, exposed on the tailnet at
`https://<tailnet>:8446/` and linked from Glance's Services page.

Bazzite ships Cockpit as a **rootful** Podman container (the stock
`cockpit-container` Quadlet and oneshot `cockpit.service`, image
`quay.io/cockpit/ws`). It needs host namespaces and rootful Podman, so it runs
under system systemd and is not managed by `scripts/stack.sh` — same host-level
category as `apps/samba`.

## Apply

```sh
apps/cockpit/setup.sh --check   # verify, change nothing
apps/cockpit/setup.sh           # prompts for sudo once
```

`setup.sh` is idempotent and handles:

- `/etc/containers/systemd/cockpit-container.container` — overrides Bazzite's
  stock unit so Cockpit's TLS listener binds `127.0.0.1:9090` only, not `:9090`
  on every interface.
- `/etc/cockpit/cockpit.conf` — renders
  `Origins = https://<tailnet>:8446` from `cockpit.conf.in` so the WebSocket
  origin check accepts the Tailscale Serve URL.
- `/etc/ssh/sshd_config.d/01-cockpit-localhost.conf` — enables password auth
  **only from loopback** (`127.0.0.1,::1`); network password auth stays off.
  Cockpit's container signs in to the host over `127.0.0.1:22`.
- Generates missing SSH host keys (`sshd-keygen.target`) before validating
  `sshd -t`, then enables and starts `sshd.service`, `cockpit.service` and
  `cockpit-container.service`.
- Registers Tailscale Serve HTTPS `:8446` ->
  `https+insecure://127.0.0.1:9090` (Cockpit's own self-signed TLS backend;
  Tailscale terminates the valid tailnet certificate).

## Use

Open `https://<tailnet>:8446/` and log in with your normal system username and
password (e.g. `rahul`). The Cockpit container connects to the host's
`cockpit-bridge`; host packages `cockpit-bridge`, `cockpit-system`,
`cockpit-podman`, `cockpit-networkmanager`, `cockpit-storaged` and
`cockpit-files` are already installed on Bazzite.

## Verify

```sh
apps/cockpit/setup.sh --check
systemctl status cockpit.service cockpit-container.service sshd.service
curl -sk https://127.0.0.1:9090/ping
tailscale serve status
```

Cockpit logs (rootful container):

```sh
journalctl -u cockpit-container.service -f
```

## Notes

- Port layout next to the existing apps: GPUStack `:8443`, ComfyUI `:8444`,
  SD WebUI `:8445`, Cockpit `:8446`.
- The Quadlet pins `quay.io/cockpit/ws:374`, matching the host's Cockpit
  packages; bump it in `cockpit-container.container.in` and re-run `setup.sh`
  when updating Cockpit.
- `setup.sh` backs up a pre-existing `/etc/cockpit/cockpit.conf` once to
  `/etc/cockpit/cockpit.conf.orig`.
