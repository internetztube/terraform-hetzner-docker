resource "null_resource" "docker_build" {
  triggers = {
    always_run = timestamp()
  }

  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    environment = {
      CONTAINERS_FOLDER_PATH           = var.containers_folder
      CONTAINERS_ARTIFACTS_FOLDER_PATH = local.container_artifacts_folder_path
    }
    command = "sh ${path.module}/scripts/docker-build.sh"
  }
}

resource "local_sensitive_file" "env_file" {
  # not ".env": the local_file this replaces is destroyed in the same apply, and destroying it deletes its file
  filename        = "${path.module}/.env.docker"
  file_permission = "0600"
  content = join("\n", [
    for env in var.env_variables : "${env.name}=${env.value}"
  ])
}

resource "null_resource" "docker_upload" {
  triggers = {
    always_run = timestamp()
  }

  depends_on = [
    null_resource.server_ready,
    null_resource.docker_build,
    local_sensitive_file.env_file,
    hcloud_volume_attachment.default
  ]

  connection {
    type        = "ssh"
    user        = "root"
    private_key = var.ssh_private_key
    host        = hcloud_server.default.ipv4_address
    timeout     = "5m"
  }

  # Upload docker-compose.yaml file.
  provisioner "file" {
    source      = var.docker_compose_file_path
    destination = "/root/docker-compose.yml"
  }

  # Upload docker-load.sh file.
  provisioner "file" {
    source      = "${path.module}/scripts/docker-load.sh"
    destination = "/root/docker-load.sh"
  }

  # Upload docker-rollback.sh file (back to an earlier release: by hand, and by docker-load.sh when a deploy does not come up).
  provisioner "file" {
    source      = "${path.module}/scripts/docker-rollback.sh"
    destination = "/root/docker-rollback.sh"
  }

  # Upload .env file.
  provisioner "file" {
    source      = local_sensitive_file.env_file.filename
    destination = "/root/.env"
  }

  # Upload docker-compose.service file.
  provisioner "file" {
    source      = "${path.module}/docker-compose.service"
    destination = "/etc/systemd/system/docker-compose.service"
  }

  # An empty container-artifacts folder: the archive of a container that was removed from the project
  # would otherwise be loaded again on every deploy. The secrets file is readable by root only.
  provisioner "remote-exec" {
    inline = [
      "set -eu",
      "chmod 600 /root/.env",
      "rm -rf /root/container-artifacts",
      "mkdir -p /root/container-artifacts"
    ]
  }

  # Upload all container-artifacts.
  provisioner "file" {
    source      = "${local.container_artifacts_folder_path}/"
    destination = "/root/container-artifacts"
  }

  # System: Reload docker service.
  provisioner "remote-exec" {
    inline = [
      "set -eu",
      "chmod 644 /etc/systemd/system/docker-compose.service",
      "systemctl daemon-reload",
      "systemctl enable docker-compose"
    ]
  }

  # Load Docker Containers
  provisioner "remote-exec" {
    inline = [
      "KEEP_RELEASES=${var.keep_releases} START_TIMEOUT=${var.start_timeout} sh /root/docker-load.sh"
    ]
  }
}
