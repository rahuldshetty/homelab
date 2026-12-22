# GPUStack

GPUStack server (control plane) behind Traefik, image
`docker.io/gpustack/gpustack:v2.3.1`. Managed like any other app:

```sh
scripts/stack.sh setup gpustack
scripts/stack.sh install gpustack
```

## URL

`https://<host>.<tailnet>.ts.net:8443/`

GPUStack serves absolute `/assets`, `/api` and `/docs` paths and has no
base-path option ([gpustack/gpustack#5270]), so it cannot share the main origin
under `/gpustack` the way qBittorrent and Calibre-Web do. It gets its own
Traefik entrypoint instead; the container still opts in with labels and Traefik
discovers it from the API stream. TLS is the tailnet certificate Traefik already
holds in its default store -- no certificate files to generate or mount (the
`GPUSTACK_SSL_*` options only matter when GPUStack serves TLS itself, which it
does not here).

The entrypoint lives in `apps/traefik/config/traefik.yml` and is published by
`apps/traefik/traefik.container`; after changing either, restart Traefik:

```sh
scripts/stack.sh restart traefik.service
```

## Data

Both directories are created with CoW disabled by `setup.sh` (nocow is fixed at
inode creation, so this has to happen before the first write).

| Host | Container | Contents |
| --- | --- | --- |
| `~/media/appdata/gpustack` | `/var/lib/gpustack` | Embedded PostgreSQL, config, generated tokens, initial admin password |
| `~/media/models/gpustack` | `/cache` | Model files (`--cache-dir`) |

Model weights are large and disposable; the database is small and not. Back up
`appdata`; prune `models` freely.

## Resource tuning

The unit runs without built-in observability or metric exporters and caps the
container's resources:

- `--disable-builtin-observability --disable-metrics` skips embedded
  Prometheus/Grafana and the metrics endpoints. Remove these flags to re-enable
  them.
- `--gateway-concurrency 2` cuts Envoy's idle RSS from ~1.9 GiB to ~0.9 GiB by
  using two gateway worker threads instead of 16. The embedded gateway stays
  enabled because model routes and external API endpoints are served there.
- `GPUSTACK_DB_POOL_SIZE=10` and `GPUSTACK_DB_MAX_OVERFLOW=5` bound embedded
  PostgreSQL's connection pool (defaults are 30/20).
- systemd `MemoryHigh=3G`, `MemoryMax=4G`, `MemorySwapMax=0`,
  `CPUWeight=50`, `CPUQuota=200%`, `TasksMax=512` guard against leaks and swap
  thrashing. The soft limit leaves headroom above the ~1.7 GiB idle footprint.

Measured idle cgroup memory is ~1.7 GiB after these changes (down from ~4 GiB
with defaults). Models remain reachable through Traefik at
`https://<host>.<tailnet>.ts.net:8443/` for clients on the tailnet.

## First login

User `admin`, password from:

```sh
podman exec gpustack cat /var/lib/gpustack/initial_admin_password
```

Change it in the UI afterwards.

## Model files

GPUStack downloads model files **on a worker** (Model Files -> Add, target
worker), into that worker's cache. With only the server running there is no
worker, so `/cache` stays empty; it is mounted now so a worker added later has a
stable, CoW-free home. A local worker is not set up here: GPUStack's worker
spawns inference containers through the container runtime socket and needs GPU
device access, which is a separate unit and a larger change than this app.

## Upgrade

Bump `Image=` in `gpustack.container`, then:

```sh
scripts/stack.sh install gpustack
```

SQLite/PostgreSQL data lives in `appdata` and is migrated on startup. Keep the
executable bit on `setup.sh`; `install` runs it again (idempotent).

[gpustack/gpustack#5270]: https://github.com/gpustack/gpustack/issues/5270
