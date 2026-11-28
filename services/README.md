# Services

Docker Compose stacks for all self-hosted services. Each service is a self-contained directory with a `docker-compose.yml`, `.env.example`, and a `README.txt` describing what to configure before deployment.

They're deployed and managed with **labber** — how to get it, set up a fresh LXC/VM, and every command: [labber/README.md](../labber/README.md). In short:

```bash
labber <svc> install      # deploy from the repo: fills in .env, checks ports and data folders
labber ls                 # what's running, and which services have updates
labber <svc> update       # new config from the repo + new images, keeping .env
```

## Adding a service

Each service directory contains:

- `docker-compose.yml` — service definition
- `.env.example` — every variable the compose file uses, with `{{ … }}` templates ([labber's `.env` templates](../labber/README.md#env-templates)) for secrets and anything machine-specific (hosts, domains). Pick the strictest generator the app documents, and use `{{ name }}` for anything that must match a value elsewhere.
- `README.txt` — short summary and list of files to edit before deployment (shown during install)
- `config/` — versioned config files (where applicable)

Services are deployed to `/opt/homelab/services/<service>/` on the target machine. Never commit a `.env`.

### Variants and optional containers (no extra service folders)

labber runs `docker compose` inside the service folder, so Compose reads two settings from `.env`. A `{{ … | choice(…) }}` template turns them into an install question:

| Need | How | Example |
|---|---|---|
| **The same app in different setups** | a shared `docker-compose.yml` plus one `compose.<variant>.yml` per variant; `.env.example`: `COMPOSE_FILE=docker-compose.yml:compose.{{ mode \| choice(a,b) }}.yml` | `traefik`: `lan` (homelab proxy) or `cf` (public, behind a Cloudflare Tunnel) |
| **Optional containers** | `profiles: [<name>]` on the container; `.env.example`: `COMPOSE_PROFILES={{ name \| default() }}` | a local ML worker that only some installs run |

- **Switching later:** change the value in `.env`, then run `labber <svc> rebuild`. It removes the other variant's containers (`down --remove-orphans`).
- **Variables:** the repo lint checks `${VARS}` in `compose.*.yml` files as well.
- **Settings only one variant uses:** give them `default()`, so the other variant can just press Enter.

### Images that go together (`labber.yml` `images:`)

Renovate updates each image on its own. When one image only works with another's version (a database, a converter, a worker released with its app), say so in `labber.yml`, and the hold check (CI on every PR) keeps them in step. Images not listed are independent.

```yaml
images:
  gotenberg: {follows: webserver, upstream: "docker/compose/docker-compose.postgres-tika.yml"}
  database: {follows: immich-server, upstream: "docker/docker-compose.yml", match: exact}
  immich-machine-learning: {follows: immich-server, same: true}
  broker: {follows: webserver}
```

| Key | Meaning |
|---|---|
| `follows` | the compose service it goes with (the leader) |
| `upstream` | the file in the leader's repo (from its image's source label; or `owner/repo:path`) that pins this image, read at the commit our leader image was built from (its OCI labels); a leader on `latest`: the default branch |
| `match` | how close ours must be to upstream's pin: `major` (default), `minor` or `exact` |
| `same: true` | released together with the leader: both images must be built from the same commit |
| neither `upstream` nor `same` | no upstream pin to check: a major step of it waits for you |

A PR that changes a leader or a follower is held when a follower no longer fits (for example a Gotenberg 9 while Paperless pins 8.x), with the reason in the CI log; an upstream file that moved holds it too. `python3 gatekeeper/companions.py` checks every `images:` block against the compose files.

## Monitoring

How VMs, LXCs and containers are watched (details in `monitoring/README.txt`):

| What | By |
|---|---|
| Every VM/LXC: up, CPU, memory, disk, network (seen from Proxmox) | pve-exporter in `monitoring` |
| Inside each guest: disk, failed services, reboot needed, stuck updates, logs | Alloy, installed by `labber setup` |
| Containers on Docker hosts: CPU, memory, restarts, OOM kills, logs; available updates | Alloy + `labber check-updates` |
| Does each service actually answer? | Uptime Kuma (`uptime-kuma`), on a different machine than `monitoring` so they watch each other |
| Dashboards | Grafana → Homelab folder: Guests, Containers, Logs, Proxmox |
| Alerts | Alertmanager → Telegram (rules tested with `make test-monitoring`) |
