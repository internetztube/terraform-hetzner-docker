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

variable "domains" {
  description = "Domains the built-in HTTPS proxy serves: domain => \"service:port\" of the compose service that answers it. Empty = no proxy"
  type        = map(string)
  default     = {}

  validation {
    condition     = alltrue([for upstream in values(var.domains) : can(regex("^[a-zA-Z0-9_.-]+:[0-9]+$", upstream))])
    error_message = "Every domain needs a target of the form \"service:port\", for example \"web:8080\"."
  }
}

variable "tls_certificate" {
  description = "Optional certificate (PEM) for all domains, e.g. a Cloudflare origin certificate. Without it the proxy gets certificates from Let's Encrypt"
  type        = string
  default     = null
}

variable "tls_private_key" {
  description = "Private key (PEM) of tls_certificate"
  type        = string
  default     = null
  sensitive   = true
}

locals {
  container_artifacts_folder_path = "${var.containers_folder}/../container-artifacts"

  proxy_enabled  = length(var.domains) > 0
  proxy_services = distinct([for upstream in values(var.domains) : split(":", upstream)[0]])
  proxy_tls      = var.tls_certificate != null && nonsensitive(var.tls_private_key != null)

  # One site per domain. "dynamic a" asks Docker's DNS for the service's containers every two seconds, so during a
  # deploy the old and the new container are both upstreams; a request that hits one that is not ready (or already
  # gone) is tried again on the other for up to ten seconds.
  caddyfile = join("\n", flatten([for domain, upstream in var.domains : concat(
    ["${domain} {"],
    local.proxy_tls ? ["\ttls /etc/caddy/cert.pem /etc/caddy/key.pem"] : [],
    [
      "\treverse_proxy {",
      "\t\tdynamic a {",
      "\t\t\tname ${split(":", upstream)[0]}",
      "\t\t\tport ${split(":", upstream)[1]}",
      "\t\t\trefresh 2s",
      "\t\t}",
      "\t\tlb_try_duration 10s",
      "\t\tfail_duration 5s",
      "\t}",
      "}",
      "",
    ],
  )]))
}
