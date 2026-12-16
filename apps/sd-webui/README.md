# SD WebUI (Forge Neo)

Host-level app: runs `~/Documents/sd-webui-forge-neo/webui-user.sh` as the
systemd user unit `sd-webui.service`. The WebUI listens on `127.0.0.1:7860`
(its default) and Tailscale Serve exposes it on the tailnet at
`https://<tailnet>:8445/` (ComfyUI uses `:8444`, GPUStack `:8443`). Glance links
to it from the Services page.

## Install

```sh
scripts/stack.sh install sd-webui   # setup, link unit, start service
scripts/stack.sh status sd-webui
scripts/stack.sh logs sd-webui.service
```

`setup.sh` registers the Tailscale Serve rule and verifies the project checkout
and venv exist. `scripts/stack.sh uninstall sd-webui` stops and unlinks the
unit; remove the forwarder manually if desired:

```sh
tailscale serve --https=8445 off
```

The unit uses `Restart=on-failure`; stopping it with `stack.sh stop sd-webui`
stops the WebUI.
