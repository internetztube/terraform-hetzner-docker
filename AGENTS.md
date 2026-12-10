# Notes for AI agents

A Terraform module: one Hetzner server that runs a project's `docker-compose.yml`. Terraform builds the images on the
machine that runs it, uploads them by SSH and starts them. It is a one-stop shop on purpose.

## Decisions that are not up for change

- **No registry, no second tool.** Images travel as `docker save` archives over SSH; the server's image store is the
  registry. No GHCR, no Kubernetes, no Swarm, no Ansible, no token of any kind on the server.
- **Everything stays in Terraform.** A deploy is `terraform apply`.
- **Simple configuration.** A new feature is one optional variable with a safe default. Nothing an existing caller
  has to change.
- **A CDN is optional.** `trusted_proxies` is the one setting for a server behind one (Cloudflare); nothing may
  depend on it.
- **What the module brings updates itself.** The proxy is the module's own software on the internet: it follows
  `caddy:2` nightly (`docker-update-proxy.sh`). The project's images are the project's business — no pull on deploy.
- **Secure without being asked.** Closed firewall, SSH keys only, automatic updates (a reboot is never automatic: the deploy says when one is waiting), a locked-down
  proxy, no secret in state or logs — all on by default, none of it a switch. Details: README "Security".
- **Few inputs.** No switch for something nobody would turn off, no two inputs that only make sense together.
- **The module is public** (Terraform registry): other people may use it. A new feature is optional with a safe
  default. A change that breaks an existing caller or changes what a deploy does goes into a new major version,
  with an entry in the README's "Upgrading" section — no compatibility shims in the code.
- **No backup feature.** A database is just another container; the backup is Hetzner's server backup
  (`backups = true`).

## Where things are

| File | What it does |
|---|---|
| `variables.tf` | every input; the proxy's Caddyfile and the `.env` content are built here as locals |
| `server.tf` | the server and its setup scripts (apt, Docker, AWS CLI) — repeatable, `set -eu` |
| `docker.tf` | build on the runner (`docker_build`), upload and start on the server (`docker_upload`) |
| `firewall.tf` | SSH always; 80/443 only with `domains` |
| `scripts/docker-build.sh` | runs locally: builds every folder in `containers_folder`, saves `<name>.tar` |
| `scripts/docker-load.sh` | runs on the server: load, release tag, rolling start, settle check, post-deploy, rollback |
| `scripts/docker-rollback.sh` | runs on the server: back to an earlier release (images + configuration) |
| `scripts/alert.sh` | runs on the server: one line to `alert_webhook` (a Sentry DSN gets an event); called by the deploy, the watchdog, the proxy update and failed jobs |
| `scripts/docker-schedule.sh` | runs on the server: turns `schedules` into systemd timers, and runs one job (`compose run --rm`) |
| `tests/*.sh` | the three scripts against a real Docker engine; CI runs them (`.github/workflows/test.yml`) |

## How a deploy works

1. `docker-build.sh` builds each container (its own `docker-build.sh` if it has one) and saves an archive.
2. Uploads: compose file, `.env` (from memory — `env_variables` is ephemeral, never in the state), proxy files, archives.
3. `docker-load.sh` on the server:
   - tags the images `<name>:release-<UTC time>`; the list is `/root/releases`, the running one `/root/release-current`
   - services behind the proxy (`domains`) start a second container beside the old one, the old one goes when the
     new one has settled
   - `docker compose up -d --remove-orphans` for the rest — only changed containers are recreated, nothing is pulled
   - waits until every container has settled, runs `post_deploy_script`
   - on any failure: restores the previous release's images **and** configuration (`/root/release-config/<release>`)
     and exits non-zero
4. Data is never rolled back. A migrated database stays migrated.

## "Settled" — read before touching `containers_settled`

Every rule here was paid for with a failed production deploy:

- Compose's own `--wait` is useless: it reports a crash loop under `restart: always` as started.
- A container that **ended with 0** is fine — a one-off migration, and also a worker that does its batch, exits and is
  started again by `restart: always`. Restart counts say nothing.
- **Containers of scheduled jobs (`compose run`, label `oneoff=True`) are not looked at**, by the settle check or
  the watchdog: a job may end while a deploy waits, and one built from a web image never passes its health check.
- A finished one-off's **health status is ignored**: built from a web image, it inherits a check it can never pass.
- A *running* container that is unhealthy fails the deploy. A worker built from a web image needs
  `healthcheck: { disable: true }` in the project's compose file.
- A crash loop is recognised by `restarting` with a non-zero exit code.

## Testing

```sh
sh tests/deploy.sh        # releases, automatic and manual rollback, configuration rollback, post-deploy step
sh tests/rolling.sh       # requests through the proxy during a good and a broken deploy: none may fail
bash tests/build-cache.sh # layer cache on a new builder (add "gha" on GitHub Actions)
HCLOUD_TOKEN=… bash tests/server/run.sh # a real server: deploy, reboot, second deploy — then deletes everything
terraform fmt -check && terraform init -backend=false && terraform validate
```

- The tests need a running Docker engine and take a few minutes. Run the one that covers what you changed.
- A change to `docker-load.sh` gets a case in `tests/deploy.sh` — put the awkward container into its compose file.
- `tests/server/run.sh` is the only test of the path through Terraform, the setup scripts, systemd and the
  volume. In CI it runs where the secret `HCLOUD_TOKEN_TEST` is (a Hetzner project that holds nothing else). It must
  leave nothing behind: everything it makes is named `tf-docker-test-…`, `sweep.sh` deletes by that prefix after
  the run, before the next one and every night, and fails if something is left. Never give a test resource
  another name, and never switch on `create_final_snapshot` or `backups` there.
- The repository is public and so are its logs. The token reaches only the steps that run `tests/server/*.sh`;
  never print the environment, use `set -x` or `TF_LOG` there, or trigger the workflow with `pull_request_target`.
- **Not covered anywhere**: Let's Encrypt (the test server has no domain), the firewall narrowed to a CDN, a
  floating IP. Say so when you report; do not write "tested" for those.
- The projects (indies.at, radiomonitoring.at) pin the module to a commit (`?ref=<sha>`). After a merge here, their
  pin has to be moved by a pull request there — merging that pull request deploys.

## Shell rules for the scripts

- `set -eu`, POSIX-ish bash; they run through `sh` on the server.
- `set -e` ignores a failure inside `a && b` / `a || b` lists and there is no `pipefail`: a step that must stop the
  deploy stands on its own line and is not piped.
- The server has python-yq and jq. macOS has a different `yq` — `tests/deploy.sh` stubs it.
- `DEPLOY_ROOT` exists so the tests can run the scripts outside `/root`. Keep every path relative to it.

## Terraform rules

- Terraform >= 1.10 (ephemeral variables). `env_variables` and `ssh_private_key` are ephemeral: they may only be
  used in provisioner and connection blocks, never in a resource argument or a `triggers` map — that would put
  secrets back into the state.
- Deploy resources are `null_resource`s with `timestamp()` triggers: they run on every apply.
- Never change something that replaces the server (`hcloud_server` arguments that force a new resource) without
  saying so loudly. `ssh_keys` and `image` are in `ignore_changes` for that reason.
- The module writes no files where Terraform runs: what goes to the server is uploaded from memory
  (`provisioner "file"` with `content`). A file beside the module would be shared by every instance of it.
- `.env` is written for compose's parser only (`local.env_file`: double quotes, `\\ " $` and line breaks escaped).
  Nothing else may read it as a shell or systemd file; `mask_secrets` decodes the same format.
- Whatever the scripts print ends in a CI log that may be public. Container output goes through `mask_secrets`
  (`docker-load.sh`), which replaces every `.env` value.

## Reporting

State what ran and where: locally, in CI, or on a real server. Mention every behaviour change for existing servers
(first apply re-running setup scripts, a firewall rule that narrows access, a container that will be recreated).
