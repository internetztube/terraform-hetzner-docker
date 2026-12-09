resource "hcloud_server" "default" {
  name         = var.name
  server_type  = var.server_type
  image        = "ubuntu-24.04"
  location     = var.location
  firewall_ids = concat(var.firewall_ids, [hcloud_firewall.ssh.id])
  keep_disk    = var.keep_disk
  backups      = var.backups

  # ipv4 needs to be enabled in order to make ipv4 floating ip work.
  public_net {
    ipv6_enabled = true
    ipv4_enabled = true
  }

  labels = {
    tf_create_final_snapshot = var.create_final_snapshot
  }

  ssh_keys = [var.ssh_key_id]

  # Final Snapshot
  provisioner "local-exec" {
    when        = destroy
    interpreter = ["/bin/bash", "-c"]
    environment = {
      SERVER_ID             = self.id
      SERVER_NAME           = self.name
      SERVER_LOCATION       = self.location
      CREATE_FINAL_SNAPSHOT = lookup(self.labels, "tf_create_final_snapshot", "false")
    }
    command = "sh ${path.module}/scripts/server-final-snapshot.sh"
  }

  # Both force a new server at Hetzner. The server holds the data: another SSH key or a new base image in a later
  # module version must not replace it. Change them on purpose (taint / -replace).
  lifecycle {
    ignore_changes = [ssh_keys, image]
  }
}

# We're using remote scripts in favor of cloud-init.yml, since with every cloud-init.yml change the server gets recreated.
# With remote scripts, we're more flexible.
resource "null_resource" "host_dependency_basic" {
  triggers = {
    last_update = "2026-12-09"
  }

  depends_on = [
    hcloud_server.default
  ]

  connection {
    type        = "ssh"
    user        = "root"
    private_key = var.ssh_private_key
    host        = hcloud_server.default.ipv4_address
    host_key    = terraform_data.ssh_host_key.output
    timeout     = "5m"
  }

  provisioner "remote-exec" {
    inline = [
      <<EOF
        # one script: without set -e only the last command's exit code counted
        set -eu
        export DEBIAN_FRONTEND=noninteractive
        apt-get update
        apt-get install -y ca-certificates unattended-upgrades curl gnupg unzip yq htop jq
      EOF
    ]
  }

  # SSH with keys only, automatic security updates (Ubuntu and Docker) with a reboot when one is needed,
  # Docker's log rotation.
  provisioner "remote-exec" {
    script = "${path.module}/scripts/server-hardening.sh"
  }
}

resource "null_resource" "host_dependency_docker" {
  triggers = {
    last_update = "2026-12-08"
  }

  depends_on = [
    null_resource.host_dependency_basic
  ]

  provisioner "remote-exec" {
    inline = [
      <<EOF
        set -eu
        export DEBIAN_FRONTEND=noninteractive

        # (no "apt-get remove" first: on a server that is already running it stopped every container.
        # apt-get install is a no-op or an upgrade there)

        # Allow internet access
        echo "net.ipv4.ip_forward=1" > /etc/sysctl.d/enable-ip-forward.conf
        sysctl --system > /dev/null

        # Add Docker's official GPG key
        install -m 0755 -d /etc/apt/keyrings
        curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
        chmod a+r /etc/apt/keyrings/docker.asc

        # Set up Docker repository
        echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $(lsb_release -cs) stable" > /etc/apt/sources.list.d/docker.list

        # Install Docker Engine, CLI, Containerd, Docker Compose
        apt-get update
        apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
      EOF
    ]

    connection {
      type        = "ssh"
      user        = "root"
      private_key = var.ssh_private_key
      host        = hcloud_server.default.ipv4_address
      host_key    = terraform_data.ssh_host_key.output
      timeout     = "5m"
    }
  }
}

resource "null_resource" "server_ready" {
  triggers = {
    always = timestamp()
  }

  depends_on = [
    null_resource.host_dependency_basic,
    null_resource.host_dependency_docker
  ]
}

# The server's SSH host key. Read once, right after the server exists (first contact is trusted — the address comes
# straight from Hetzner's API), kept in the state, and from then on every connection verifies it: a server that
# answers with another key is refused. A replaced server gets a new reading.
#
# A new server writes its host keys during its first boot, and sshd can answer before the last one is there: a key
# read in that moment is not the one the server ends up with ("knownhosts: key mismatch" on every connection after
# it — seen on a real server). So the first contact is a login that waits until the first boot is over, and the
# key is read after it. That one connection is not verified; it sends nothing but the command below.
resource "terraform_data" "first_boot" {
  triggers_replace = hcloud_server.default.id

  provisioner "remote-exec" {
    inline = ["timeout 300 cloud-init status --wait > /dev/null 2>&1 || true"]

    connection {
      type        = "ssh"
      user        = "root"
      private_key = var.ssh_private_key
      host        = hcloud_server.default.ipv4_address
      timeout     = "5m"
    }
  }
}

data "external" "ssh_host_key" {
  depends_on = [terraform_data.first_boot]

  program = ["sh", "${path.module}/scripts/ssh-host-key.sh"]
  query = {
    host = hcloud_server.default.ipv4_address
  }
}

resource "terraform_data" "ssh_host_key" {
  triggers_replace = hcloud_server.default.id
  input            = data.external.ssh_host_key.result.key

  lifecycle {
    ignore_changes = [input]
  }
}
