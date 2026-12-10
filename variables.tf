variable "name" {
  description = "Prefix used for all created resources"
  type        = string
}

variable "server_type" {
  description = "Hetzner server type such as cx22"
  type        = string
}

variable "location" {
  description = "Hetzner data center location identifier"
  type        = string
}

variable "floating_ip" {
  description = "Optional floating IP configuration"
  type = object({
    id         = number
    ip_address = string
    type       = string
  })
  default = null
}

variable "volume" {
  description = "Optional volume to attach; only ext4 supported"
  type = object({
    id = number
  })
  default = null
}

variable "ssh_key_id" {
  description = "Identifier of the Hetzner SSH key to provision"
  type        = string
}

variable "ssh_private_key" {
  description = "Private key used for remote provisioning"
  type        = string
  sensitive   = true
  ephemeral   = true # never written to the state or a plan file
}

variable "keep_disk" {
  description = "Keep existing disk when server image changes"
  type        = bool
  default     = true
}

variable "containers_folder" {
  description = "Path to Docker container build contexts"
  type        = string
}

variable "backups" {
  description = "Enable Hetzner automatic backups"
  type        = bool
  default     = true
}

variable "docker_compose_file_path" {
  description = "Path to docker-compose.yml that should be deployed"
  type        = string
}

variable "firewall_ids" {
  description = "Additional firewall IDs to attach to the server"
  type        = list(number)
  default     = []
}

variable "create_final_snapshot" {
  description = "Create final snapshot on destroy; requires hcloud token in env"
  type        = bool
  default     = true
}

variable "env_variables" {
  description = "Extra environment variables passed to docker-compose"
  type        = list(object({ name = string, value = string }))
  default     = []
  ephemeral   = true # secrets: never written to the state or a plan file, uploaded straight to the server

  validation {
    condition     = alltrue([for env in var.env_variables : can(regex("^[A-Za-z_][A-Za-z0-9_]*$", env.name))])
    error_message = "A name in env_variables may only consist of letters, digits and underscores, and not start with a digit."
  }
}

variable "keep_releases" {
  description = "How many deploys stay on the server as images to roll back to"
  type        = number
  default     = 5
}

variable "start_timeout" {
  description = "Seconds the containers get to come up before a deploy rolls back; 0 disables the check"
  type        = number
  default     = 300
}

variable "post_deploy_script" {
  description = "Shell commands run on the server after the containers came up (migrations, cache warm-up). If one fails, the deploy puts the previous release back and fails"
  type        = string
  default     = ""
}

variable "alert_webhook" {
  description = "Webhook URL that is told when something went wrong on the server: a deploy that was rolled back, a container restarted for failing its health check, a failed scheduled job, a disk over 90%, a waiting reboot. Gets a POST with {\"text\": \"…\"} (Slack, Mattermost, Google Chat; Discord with /slack at the end of the URL). A Sentry DSN gets an error event instead. Empty = nobody is told"
  type        = string
  default     = ""
  sensitive   = true
  ephemeral   = true # whoever has the URL can post: uploaded straight to the server, never in the state
}

variable "schedules" {
  description = "Commands that run at set times, each in a new container of a compose service: name => service, command (run by the image's sh) and schedule (a systemd calendar time: \"hourly\", \"*:0/15\", \"*-*-* 03:00\")"
  type = map(object({
    service  = string
    command  = string
    schedule = string
  }))
  default = {}

  validation {
    condition     = alltrue([for name in keys(var.schedules) : can(regex("^[a-z0-9][a-z0-9-]*$", name))])
    error_message = "A name in schedules may only consist of lowercase letters, digits and hyphens."
  }
}

variable "domains" {
  description = "Domains the built-in HTTPS proxy serves: domain => the compose service and port that answer it. Empty = no proxy"
  type = map(object({
    service = string
    port    = number
  }))
  default = {}
}

variable "trusted_proxies" {
  description = "Address ranges (CIDR) of a CDN or load balancer in front of the server; empty = visitors reach the server directly. With it, the proxy's ports are open to these ranges only, their X-Forwarded-For / X-Forwarded-Proto are believed, and plain HTTP is answered instead of redirected (a CDN that connects by HTTP would loop)"
  type        = list(string)
  default     = []
}

locals {
  container_artifacts_folder_path = "${var.containers_folder}/../container-artifacts"

  proxy_enabled = length(var.domains) > 0
  behind_cdn    = length(var.trusted_proxies) > 0
  proxy_sources = local.behind_cdn ? var.trusted_proxies : ["0.0.0.0/0", "::/0"]
  # the newest release of major version 2: docker-update-proxy.sh pulls it every night (security fixes)
  proxy_image   = "caddy:2"
  proxy_compose = <<-EOT
    services:
      edge-proxy:
        image: ${local.proxy_image}
        restart: always
        ports:
          - "80:80"
          - "443:443"
          - "443:443/udp"
        # The one container that faces the internet: a read-only file system, no privileges but binding its
        # ports, and no way to gain any.
        read_only: true
        cap_drop: [ALL]
        cap_add: [NET_BIND_SERVICE]
        security_opt: ["no-new-privileges:true"]
        tmpfs: [/config]
        volumes:
          - ./proxy:/etc/caddy:ro
          - ./proxy-data:/data
  EOT
  # compose's .env on the server. Built from ephemeral values, so it exists only while Terraform runs
  env_file = join("\n", concat(
    # every value in double quotes with \\ " $ and line breaks escaped: compose hands it to the containers exactly
    # as given (unquoted, "pa$word", "a #b" or a private key over several lines arrived broken)
    [for env in var.env_variables : "${env.name}=\"${replace(replace(replace(replace(replace(env.value, "\\", "\\\\"), "\"", "\\\""), "$", "\\$"), "\n", "\\n"), "\r", "\\r")}\""],
    # with domains, compose reads the proxy's file on top of the project's own
    local.proxy_enabled ? ["COMPOSE_FILE=docker-compose.yml:proxy/docker-compose.yml"] : [],
  ))
  proxy_services = distinct([for domain in values(var.domains) : domain.service])

  # One site per domain. "dynamic a" asks Docker's DNS for the service's containers every two seconds, so during a
  # deploy the old and the new container are both upstreams; a request that hits one that is not ready (or already
  # gone) is tried again on the other for up to ten seconds.
  caddyfile = join("\n", concat(
    local.behind_cdn ? ["{", "\tservers {", "\t\ttrusted_proxies static ${join(" ", var.trusted_proxies)}", "\t}", "}", ""] : [],
    local.caddy_sites,
  ))
  caddy_sites = flatten([for name, domain in var.domains : concat(
    [local.behind_cdn ? "http://${name}, https://${name} {" : "${name} {"],
    [
      "\treverse_proxy {",
      "\t\tdynamic a {",
      "\t\t\tname ${domain.service}",
      "\t\t\tport ${domain.port}",
      "\t\t\trefresh 2s",
      "\t\t}",
      "\t\tlb_try_duration 10s",
      "\t\tfail_duration 5s",
      "\t}",
      "}",
      "",
    ],
  )])
}
