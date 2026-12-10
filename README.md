# Hetzner Terraform Docker

Terraform module that provisions a Hetzner Cloud server and deploys containers via Docker Compose. The module handles
server creation, optional volume and floating IP attachment, and uploads container images to the host.

## Features

- One `terraform apply` builds the images, uploads them and starts them — no registry, no second tool
- Built-in HTTPS proxy: several domains on one server, certificates handled (`domains`)
- A changed service behind the proxy is replaced without a gap
- Releases on the server: automatic rollback when a deploy does not come up, manual rollback to any kept release
- Steps after the start (migrations) that roll the deploy back when they fail (`post_deploy_script`)
- Scheduled jobs in a container of your own service (`schedules`)
- Alerts to a chat webhook when a deploy rolled back, a container was restarted, a disk fills up (`alert_webhook`)
- Secrets never reach the Terraform state
- Layer cache between CI runs
- Volume, floating IP, backups, final snapshot on destroy
- Custom `docker build` commands via `docker-build.sh` scripts

Working on this module with an AI agent: see [AGENTS.md](AGENTS.md).

## Requirements

- Terraform >= 1.10
- Hetzner Cloud provider
- Docker installed locally (for building images)
- `docker` and `docker-compose` commands available in your PATH
- SSH key pair for server provisioning and deployment

## Usage

### Basic Example

```terraform
module "main" {
  source                   = "internetztube/docker/hetzner"
  name                     = "main"
  server_type              = "cx22"
  location                 = "nbg1"
  ssh_key_id               = hcloud_ssh_key.default.id
  ssh_private_key          = var.ssh_private_key
  containers_folder        = abspath("./containers")
  docker_compose_file_path = abspath("./containers/docker-compose.yml")
}
```

<details>
<summary><b>Complete Example with Optional Features</b></summary>

```terraform
resource "hcloud_ssh_key" "default" {
  name       = "main"
  public_key = var.ssh_public_key
}

resource "hcloud_floating_ip" "main" {
  type     = "ipv4"
  location = "nbg1"
}

resource "hcloud_volume" "main" {
  name     = "main"
  size     = 10
  location = "nbg1"
  format   = "ext4"
}

module "main" {
  source                   = "internetztube/docker/hetzner"
  name                     = "main"
  server_type              = "cx22"
  location                 = "nbg1"
  floating_ip              = hcloud_floating_ip.main
  volume                   = hcloud_volume.main
  backups                  = true
  create_final_snapshot    = true
  containers_folder        = abspath("./containers")
  docker_compose_file_path = abspath("./containers/docker-compose.yml")
  ssh_key_id               = hcloud_ssh_key.default.id
  ssh_private_key          = var.ssh_private_key
  env_variables            = [
    { name = "APP_ENV", value = "production" },
    { name = "APP_DEBUG", value = "false" },
    { name = "DATABASE_URL", value = var.database_url }
  ]

  # HTTPS proxy: domain => compose service and port (opens 80/443, gets certificates)
  domains = {
    "example.com"      = { service = "web", port = 8080 }
    "shop.example.com" = { service = "shop", port = 3000 }
  }

  # runs on the server after the containers came up; a failing command rolls the deploy back
  post_deploy_script = <<-EOT
    docker compose exec -T web php artisan migrate --force
  EOT
}
```

</details>

## How It Works

The module follows a three-phase deployment process:

1. **Build Phase**: Docker images are built locally from your `containers_folder`
2. **Transfer Phase**: Images are saved using `docker save` and transferred to the server via SSH
3. **Deploy Phase**: Images are loaded with `docker load` and tagged as a release; Docker Compose starts what
   changed; the deploy waits until the containers have settled and otherwise puts the previous release back

A default SSH firewall is automatically created and attached to the server.

When you run `terraform apply` again, the module rebuilds changed images and redeploys the containers.

## Configuration

### Project Structure

The `containers_folder` should contain your Docker Compose file and service build contexts:

```
./containers/
├── docker-compose.yml
├── web/
│   ├── Dockerfile
│   ├── docker-build.sh
│   └── ...
└── queue/
    ├── Dockerfile
    ├── docker-build.sh
    └── ...
```

**Docker Image Tagging**: Images are tagged based on the folder name. In the example above, the module
creates `web:latest` and `queue:latest` images.

**Custom Build Commands**: Each service folder can include a `docker-build.sh` script for custom build steps executed
before `docker build`.

```shell
#!/bin/bash
# Example docker-build.sh
echo $CONTAINER_TAG
docker build --build-arg nvmrc="$(cat src/.nvmrc)" -t "${CONTAINER_TAG}" -f Dockerfile .
```

**Environment Variables**: Variables from `env_variables` are written to `./.env` on the server and are available
within `docker-compose.yml` using `${VARIABLE_NAME}` syntax. A value arrives exactly as given — `$`, `#`, quotes,
spaces and line breaks included (a private key over several lines) — so pass it as it is, without quoting it yourself.

**Example docker-compose.yml**:

```yaml
services:
  web:
    image: web:latest
    restart: always
    user: "3000:3000"
    volumes:
      - ./storage/web/storage:/app/storage
    env_file:
      - ./.env
    ports:
      - "80:8080"
  queue:
    image: queue:latest
    restart: always
    cpus: 0.5
    user: "3000:3000"
    volumes:
      - ./storage/web/storage:/app/storage
    env_file:
      - ./.env
  mysql:
    image: mysql:9
    ports:
      - 3306:3306
    volumes:
      - ./storage/mysql:/var/lib/mysql
    environment:
      MYSQL_DATABASE: ${CRAFT_DB_DATABASE}
      MYSQL_USER: ${CRAFT_DB_USER}
      MYSQL_PASSWORD: ${CRAFT_DB_PASSWORD}
      MYSQL_ROOT_PASSWORD: ${CRAFT_DB_PASSWORD}
```

### Persistent Storage

When using volumes, ensure your `docker-compose.yml` maps them to paths that persist across container restarts:

```yaml
volumes:
  - ./storage/web/storage:/app/storage  # Mounted on host
  - ./storage/mysql:/var/lib/mysql      # Database persists here
```

For a service with `user:`, the module creates the host folders of its volumes that do not exist yet, owned by that
user. A folder that exists is left alone, with its owner and modes.

If you attach a Hetzner volume, it will be mounted at `/root/volume` on the server. You can reference this path in
your `docker-compose.yml` volume mappings. Docker starts only when the volume is mounted: after a reboot without it
the server still answers SSH, but no container runs — and none writes into the empty folder underneath.

### SSH Key Requirements

The module requires both a public and private SSH key:

- **Public Key**: Added to Hetzner Cloud via `hcloud_ssh_key` resource and used for server provisioning
- **Private Key**: Passed to the module via `ssh_private_key` parameter for SSH connections during deployment

The private key is used to transfer Docker images and execute deployment commands on the server.

### Final Snapshot on Destroy

If `create_final_snapshot` is enabled (default: `true`), the module creates a snapshot when destroying the server. This
requires the `HCLOUD_TOKEN` environment variable to be set in your CI/CD pipeline or local environment:

```bash
export HCLOUD_TOKEN=your_hetzner_api_token
terraform destroy
```

The destroy waits until Hetzner reports the snapshot as finished (up to 60 minutes) and stops if it fails, so the
server is never deleted before its snapshot exists. `jq` and `curl` are needed where Terraform runs.

### Releases and rollback

The server's own image store works as the registry. Every deploy tags its images `<container>:release-<time>`; the
newest `keep_releases` (default 5) stay on the server, listed oldest first in `/root/releases`. The one that runs is in
`/root/release-current`.

A deploy only recreates the containers whose image or configuration changed, so a database container keeps running.
After the start the deploy waits until every container has been running for ten seconds without a restart (and is
healthy, if it has a health check) — up to `start_timeout` seconds. If they do not come up, the deploy puts the
previous release back and fails.

By hand, or from your own deploy steps when one of them fails:

```bash
ssh root@<server> sh /root/docker-rollback.sh              # the release before the one that runs
ssh root@<server> sh /root/docker-rollback.sh 20261208-201737   # a named release
```

A rollback restores the images and the configuration they ran with (compose file, `.env`, proxy files — kept per
release in `/root/release-config`, readable by root only). Not data: a database that a deploy already migrated stays
migrated. After rotating a secret, the old value stays in the kept releases until they age out.

A deploy does not run `docker compose pull`: an image from a registry is fetched when it is missing and stays as it
is afterwards. To update one, change its tag.

`sh tests/deploy.sh`, `sh tests/rolling.sh` and `sh tests/build-cache.sh` (also in CI, `.github/workflows/test.yml`) run the deploy, rollback, rolling start
and build scripts against a local Docker engine. `tests/server/run.sh` runs the whole module on a real server at
Hetzner (deploy, reboot, second deploy) and deletes everything it made afterwards; in CI it needs the secret
`HCLOUD_TOKEN_TEST`: the token of a Hetzner project that holds nothing else.

### Guards

- **Disk space.** Before the images are loaded, the deploy checks that they fit with 1 GB to spare. If not, the
  oldest releases are removed first (never the one that runs); if it is still short, the deploy stops before it
  changed anything and prints what takes the space.
- **Crash loops end the wait early.** A container that has crashed five times in a row fails the deploy after a
  minute instead of after the whole `start_timeout`.
- **Unhealthy containers are restarted.** Docker restarts a container that crashed, not one that runs and fails its
  health check. A timer on the server checks every minute and restarts those. It only helps services that have a `healthcheck`.

### Alerts

A server that runs on its own should say when something went wrong. With `alert_webhook` it posts one line to a
chat channel:

- a deploy did not come up and was rolled back (or the rollback failed)
- a container failed its health check and was restarted
- a scheduled job failed
- a disk is more than 90% full
- a security update is waiting for a reboot
- the proxy's nightly update did not stay up

```hcl
alert_webhook = var.slack_webhook_url
```

The request is a POST with `{"text": "<server name>: what happened"}`. Slack, Mattermost and Google Chat take that
as it is; Discord does with `/slack` at the end of its webhook URL. The same message is sent once a day at most.
The URL is ephemeral like the other secrets: on the server (`/root/alert-webhook`, root only), never in the state.

A Sentry DSN works in place of the webhook URL: the message arrives there as an error event with the server's name,
and Sentry's own alert rules do the telling. These events count against the project's error quota like any other.

```hcl
alert_webhook = var.sentry_dsn
```

### Scheduled jobs

Commands that run at set times, each in a new container of one of your compose services — with the service's image,
environment, volumes and network, beside the one that runs:

```hcl
schedules = {
  import  = { service = "web", command = "php craft instagram/import", schedule = "hourly" }
  cleanup = { service = "web", command = "php craft gc && php craft clear-caches/all", schedule = "*-*-* 03:30" }
}
```

`schedule` is a [systemd calendar time](https://www.freedesktop.org/software/systemd/man/systemd.time.html#Calendar%20Events)
in the server's time zone (UTC): `hourly`, `daily`, `*:0/15` (every 15 minutes), `Mon *-*-* 06:00`. A time systemd
does not understand stops the deploy before it changed anything. The command runs through the image's `sh`.

- Output: `journalctl -u schedule-import`. What is planned next: `systemctl list-timers 'schedule-*'`.
- By hand: `ssh root@server systemctl start schedule-import`.
- A job never runs twice at once, and none starts while a deploy runs.
- A failed job is reported to `alert_webhook`.
- A job taken out of `schedules` is removed from the server with the next deploy.

### Security

What the module sets up without being asked:

- **Closed by default.** The module's firewall opens SSH (22) and ping, and 80/443 only when `domains` is set. A
  `ports:` line in the compose file publishes a port on the server, but nothing reaches it from outside unless a
  firewall of your own (`firewall_ids`) opens it.
- **SSH with keys only.** Password and keyboard-interactive logins are switched off on the server. Terraform checks
  the server's host key on every connection.
- **Updates install themselves.** Ubuntu's security updates and Docker's engine daily; the built-in proxy every
  night. Docker's own updates do not stop the containers (`live-restore`). The server never reboots on its own:
  when an update needs a reboot (a kernel), every deploy ends with a note saying so, and you pick the moment.
- **The proxy is locked down.** It is the one container that faces the internet: read-only file system, every
  Linux capability dropped except binding its ports, no way to gain privileges.
- **Secrets** are never in the state, in a plan file or on the runner's disk; on the server `.env` is readable by
  root only, and failure output masks its values.
- **Container logs rotate** (3 × 10 MB per container), so a chatty or attacked service cannot fill the disk.

What stays with the project:

- **Its own images.** A base image named in a Dockerfile is as new as the last deploy; an image named in the
  compose file (a database) is never updated on its own. Deploy regularly, and move such tags deliberately.
- **Who may reach SSH.** Port 22 is open to everyone because a CI runner has no fixed address. Keys only, so
  that is a nuisance in the log, not a way in.
- **Services see each other.** The proxy shares the compose network with the project's services. Give a database
  no `ports:` and its own credentials.
- **An existing `/etc/docker/daemon.json`** is left alone — the log rotation and `live-restore` are then yours to set.

### Domains and HTTPS

One map turns on a built-in proxy (Caddy) that answers on ports 80 and 443 and sends each domain to a service of
your compose file. HTTPS is automatic: the proxy gets and renews a certificate per domain on its own.

```hcl
module "app" {
  # …
  domains = {
    "example.com"      = { service = "web", port = 8080 }
    "shop.example.com" = { service = "shop", port = 3000 }
  }
}
```

That is the whole configuration. The module adds the proxy to the compose project, opens the ports in its firewall and
gets a certificate per domain from Let's Encrypt. The services need no `ports:` of their own — remove a `"80:…"`
mapping, the proxy holds port 80.

- **No gap on deploy**: a service behind the proxy is replaced by starting the new container beside the old one; the
  old one goes when the new one has settled. This needs a service that can run twice for a moment — no
  `container_name`, no host port — and applies when only its image changed.
- **Behind a CDN or load balancer** (Cloudflare with proxied DNS), one more line:
  `trusted_proxies = concat(data.cloudflare_ip_ranges.cf.ipv4_cidrs, data.cloudflare_ip_ranges.cf.ipv6_cidrs)`.
  It does three things that belong together: ports 80/443 are open to these ranges only (nobody reaches the server
  past the CDN), the proxy believes their `X-Forwarded-For` / `X-Forwarded-Proto` (the services see the visitor's
  address and scheme), and plain HTTP is answered instead of redirected (a CDN that connects by HTTP — Cloudflare
  "Flexible" — would loop; the certificate arrives in the background, so the zone can move to "Full (strict)" at
  any time). A firewall of your own that opens port 80 (`firewall_ids`) has to be narrowed as well.
- **The proxy updates itself.** It faces the internet, so it does not wait for a deploy: every night (around 03:00
  server time) the server pulls `caddy:2` — the newest release of major version 2 — and, if a new one arrived,
  recreates the proxy. That takes a second or two. A new version that does not stay up is replaced by the one that
  ran before. `journalctl -u docker-update-proxy` shows what happened.
- The proxy's service is called `edge-proxy`; its certificates live in `/root/proxy-data`.

### Steps after the start

```hcl
post_deploy_script = <<-EOT
  docker compose exec -T web php artisan migrate --force
EOT
```

Runs on the server in `/root` after the containers came up. If a command fails, the deploy puts the previous release
back and fails — the same way back as for a container that does not start.

### Build cache

A CI runner is new on every run and builds every layer again. With a buildx builder of the docker-container driver the
build keeps its layers between runs — on GitHub Actions in GitHub's own cache, no registry and no token of your own:

```yaml
- uses: docker/setup-buildx-action@v3
- uses: crazy-max/ghaction-github-runtime@v3   # exposes the cache to the build
```

Anywhere else, point `BUILD_CACHE_DIR` at a folder that survives between runs. A `docker-build.sh` of your own passes
the flags on: `docker build ${DOCKER_BUILD_ARGS:-} -t "${CONTAINER_TAG}" .` Without such a builder nothing changes.

### Secrets

`env_variables` and `ssh_private_key` are ephemeral: Terraform never writes them to the state or to a plan file, the
`.env` goes from memory straight to the server (needs Terraform 1.10 or newer). What Terraform creates itself — an
access key from another resource that you pass in — is in the state by that resource, not by this module. A state
written by an older version of the module still holds the old `.env`: rotate what was in it, or delete the old state
versions.

### SSH host key

The server's SSH host key is read once, right after the server exists, and kept in the state. Every later
connection verifies it: a machine that answers on the server's address with another key is refused ("key mismatch").
A replaced server is read again. The first contact itself is trusted — the address comes from Hetzner's API.
Needs `ssh-keyscan` where Terraform runs.

### Changing the SSH key or base image

Both would make Hetzner build a new server, so the module ignores changes to them on an existing one. To replace a
server on purpose: `terraform apply -replace='module.<name>.hcloud_server.default'`.

## Inputs

| Name                     | Description                                                    | Type                                                | Default | Required |
|--------------------------|----------------------------------------------------------------|-----------------------------------------------------|---------|:--------:|
| name                     | Prefix used for all created resources                          | string                                              | n/a     |   yes    |
| server_type              | Hetzner server type such as cx22                               | string                                              | n/a     |   yes    |
| location                 | Hetzner data center location identifier                        | string                                              | n/a     |   yes    |
| floating_ip              | Optional floating IP configuration                             | object({id number, ip_address string, type string}) | null    |    no    |
| volume                   | Optional volume to attach; only ext4 supported                 | object({id number})                                 | null    |    no    |
| ssh_key_id               | Identifier of the Hetzner SSH key to provision                 | string                                              | n/a     |   yes    |
| ssh_private_key          | Private key used for remote provisioning                       | string                                              | n/a     |   yes    |
| keep_disk                | Keep existing disk when server image changes                   | bool                                                | true    |    no    |
| containers_folder        | Path to Docker container build contexts                        | string                                              | n/a     |   yes    |
| backups                  | Enable Hetzner automatic backups                               | bool                                                | true    |    no    |
| docker_compose_file_path | Path to docker-compose.yml that should be deployed             | string                                              | n/a     |   yes    |
| firewall_ids             | Additional firewall IDs to attach to the server                | list(number)                                        | []      |    no    |
| create_final_snapshot    | Create final snapshot on destroy; requires HCLOUD_TOKEN in env | bool                                                | true    |    no    |
| env_variables            | Extra environment variables passed to docker-compose           | list(object({name string, value string}))           | []      |    no    |
| keep_releases            | Deploys kept on the server as images to roll back to           | number                                              | 5       |    no    |
| start_timeout            | Seconds the containers get to come up; 0 disables the check    | number                                              | 300     |    no    |
| post_deploy_script       | Shell commands run on the server after the start               | string                                              | ""      |    no    |
| trusted_proxies          | CIDR ranges of a CDN / load balancer in front of the server       | list(string)                                    | []      |    no    |
| domains                  | Domain => service and port for the built-in HTTPS proxy        | map(object({service string, port number}))          | {}      |    no    |
| alert_webhook            | Webhook URL told when something went wrong on the server       | string                                              | ""      |    no    |
| schedules                | Name => service, command and schedule (systemd calendar time)  | map(object({service string, command string, schedule string})) | {} |    no    |

## Outputs

| Name            | Description                       |
|-----------------|-----------------------------------|
| server_id       | ID of the created server          |
| server_ipv4     | Public IPv4 address of the server |
| server_ipv6     | Public IPv6 address of the server |
| firewall_id_ssh | ID of the default SSH firewall    |

## Limitations & Notes

- Only ext4 formatted volumes are supported
- A rollback covers images and configuration, not data
- Without `domains` a changed container is replaced in place: a few seconds without it
- HTTPS and routing by domain are built in (`domains`); off by default
- Volume backups must be managed separately (use Hetzner server backups instead)

## Upgrading from 1.x to 2.0

2.0 changes how a deploy behaves. Read this before moving an existing server to it.

- **The server installs Docker engine updates itself** (the containers keep running), and password logins over
  SSH are switched off.
- **Terraform >= 1.10** and one more provider (`hashicorp/external`); `ssh-keyscan` where
  Terraform runs. With a committed `.terraform.lock.hcl`, run `terraform providers lock` once.
- **`env_variables` and `ssh_private_key` are ephemeral.** They can no longer be used anywhere that ends in the
  state. Passing them in works as before.
- **Values in `env_variables` arrive exactly as given.** Before, `$NAME` inside a value was replaced, ` #` cut it
  off and a line break ended it. If you quoted or escaped a value to get around that (`"..."`, `$$`), take the
  quoting out again. Names may only consist of letters, digits and underscores.
- **Existing volume folders are no longer re-owned.** The module used to `chown -R` and `chmod -R 775` them on
  every deploy; now it only creates the ones that are missing. If you change a service's `user:`, change the
  folder's owner yourself.
- **With a volume, Docker waits for its mount** at boot.
- **A deploy waits until the containers have settled** and rolls back otherwise. Two things that were silently
  accepted before now fail a deploy: a running container that is unhealthy (a worker built from a web image inherits
  that image's health check — add `healthcheck: { disable: true }`), and a container in a failing restart loop.
- **No `docker compose pull` on deploy.** A registry image is fetched when missing and then stays; change its tag
  to update it. `pull_policy: never` on locally built images is no longer needed.
- **Only changed containers are recreated.** A deploy used to restart everything.
- **The first apply on an existing server** runs the setup scripts again (a Docker package upgrade restarts the
  containers), reads the SSH host key, and records what runs as the release `initial`.
- **Containers that fail their health check are restarted** every minute.
- **The AWS CLI is no longer installed** on new servers.
- Everything else is opt-in: `domains`, `trusted_proxies`, `post_deploy_script`.
