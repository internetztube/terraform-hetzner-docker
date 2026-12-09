# A real server at Hetzner with everything the module has: volume, proxy, awkward secrets.
# Run by .github/workflows/test.yml (job "server"), checked by check.sh, removed by sweep.sh.

terraform {
  required_providers {
    hcloud = {
      source = "hetznercloud/hcloud"
    }
  }
}

provider "hcloud" {} # HCLOUD_TOKEN

variable "name" {
  type = string # starts with "tf-docker-test-": sweep.sh deletes by that prefix
}

variable "ssh_public_key" {
  type = string
}

variable "ssh_private_key" {
  type      = string
  sensitive = true
  ephemeral = true
}

variable "server_type" {
  type    = string
  default = "cx23"
}

variable "location" {
  type    = string
  default = "nbg1"
}

resource "hcloud_ssh_key" "test" {
  name       = var.name
  public_key = var.ssh_public_key
}

resource "hcloud_volume" "test" {
  name     = var.name
  size     = 10
  location = var.location
}

module "server" {
  source = "../.."

  name                     = var.name
  server_type              = var.server_type
  location                 = var.location
  ssh_key_id               = hcloud_ssh_key.test.id
  ssh_private_key          = var.ssh_private_key
  volume                   = hcloud_volume.test
  backups                  = false
  create_final_snapshot    = false # nothing may be left behind
  containers_folder        = "${path.module}/containers"
  docker_compose_file_path = "${path.module}/docker-compose.yml"

  # every character that used to break the .env
  env_variables = [
    { name = "AWKWARD", value = "pa$word \"quoted\" it's #hash \\ back`tick` a=b" },
    { name = "SEVERAL_LINES", value = "first line\nsecond line" },
  ]

  schedules = {
    heartbeat = { service = "app", command = "date >> /data/heartbeat", schedule = "hourly" }
    broken    = { service = "app", command = "exit 3", schedule = "*-*-* 04:00" }
  }
  # nobody listens there: an alert that cannot be delivered must not break a job or a deploy
  alert_webhook = "http://127.0.0.1:9/nobody"

  # as behind a CDN: plain HTTP is answered, so the test reaches the app through the proxy without a certificate
  domains         = { "test.example" = { service = "app", port = 8080 } }
  trusted_proxies = ["0.0.0.0/0", "::/0"]
}

output "ip" {
  value = module.server.server_ipv4
}
