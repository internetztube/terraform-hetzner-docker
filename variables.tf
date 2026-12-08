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

variable "restart_unhealthy" {
  description = "Restart a container whose health check says unhealthy (checked every minute). Docker itself only restarts containers that crashed"
  type        = bool
  default     = true
}

variable "post_deploy_script" {
  description = "Shell commands run on the server after the containers came up (migrations, cache warm-up). If one fails, the deploy puts the previous release back and fails"
  type        = string
  default     = ""
}

variable "domains" {
  description = "Domains the built-in HTTPS proxy serves: domain => the compose service and port that answer it. Empty = no proxy"
  type = map(object({
    service = string
    port    = number
    https   = optional(bool, true) # false: plain HTTP for this domain (TLS ends somewhere else)
    # false: plain HTTP is answered too instead of redirected to HTTPS — for a domain behind a CDN that still
    # connects by HTTP (Cloudflare "Flexible"): a redirect would loop there
    redirect_http = optional(bool, true)
  }))
  default = {}
}

variable "proxy_image" {
  description = "Image of the built-in proxy. A fixed version: a floating tag would give every server whatever was newest on its first deploy"
  type        = string
  default     = "caddy:2.11.9"
}

variable "firewall_trusted_proxies_only" {
  description = "Open the proxy's ports (80/443) only to trusted_proxies instead of to everyone: nobody reaches the server past the CDN. Certificates are then validated through the CDN"
  type        = bool
  default     = false

  validation {
    condition     = !var.firewall_trusted_proxies_only || length(var.trusted_proxies) > 0
    error_message = "firewall_trusted_proxies_only needs trusted_proxies: with an empty list nobody could reach the server."
  }
}

variable "trusted_proxies" {
  description = "Address ranges (CIDR) of a CDN or load balancer in front of the server. Only from these the built-in proxy believes X-Forwarded-For / X-Forwarded-Proto, so the services see the visitor's address and scheme. Empty: the server is reached directly"
  type        = list(string)
  default     = []
}

locals {
  container_artifacts_folder_path = "${var.containers_folder}/../container-artifacts"

  proxy_enabled = length(var.domains) > 0
  proxy_sources = var.firewall_trusted_proxies_only ? var.trusted_proxies : ["0.0.0.0/0", "::/0"]
  # compose's .env on the server. Built from ephemeral values, so it exists only while Terraform runs
  env_file = join("\n", concat(
    [for env in var.env_variables : "${env.name}=${env.value}"],
    # with domains, compose reads the proxy's file on top of the project's own
    local.proxy_enabled ? ["COMPOSE_FILE=docker-compose.yml:proxy/docker-compose.yml"] : [],
  ))
  proxy_services = distinct([for domain in values(var.domains) : domain.service])

  # One site per domain. "dynamic a" asks Docker's DNS for the service's containers every two seconds, so during a
  # deploy the old and the new container are both upstreams; a request that hits one that is not ready (or already
  # gone) is tried again on the other for up to ten seconds.
  caddyfile = join("\n", concat(
    length(var.trusted_proxies) > 0 ? ["{", "\tservers {", "\t\ttrusted_proxies static ${join(" ", var.trusted_proxies)}", "\t}", "}", ""] : [],
    local.caddy_sites,
  ))
  caddy_sites = flatten([for name, domain in var.domains : concat(
    [!domain.https ? "http://${name} {" : domain.redirect_http ? "${name} {" : "http://${name}, https://${name} {"],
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
