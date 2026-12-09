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

# The proxy (only running with var.domains): its files are always written and uploaded to /root/proxy, the
# COMPOSE_FILE line above decides whether compose uses them.
resource "local_file" "proxy_compose" {
  filename = "${path.module}/.proxy/docker-compose.yml"
  content  = <<-EOT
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
}

resource "local_file" "proxy_caddyfile" {
  filename = "${path.module}/.proxy/Caddyfile"
  content  = local.caddyfile
}


resource "null_resource" "docker_upload" {
  triggers = {
    always_run = timestamp()
  }

  depends_on = [
    null_resource.server_ready,
    null_resource.docker_build,
    local_file.proxy_compose,
    local_file.proxy_caddyfile,
    hcloud_volume_attachment.default
  ]

  connection {
    type        = "ssh"
    user        = "root"
    private_key = var.ssh_private_key
    host        = hcloud_server.default.ipv4_address
    host_key    = terraform_data.ssh_host_key.output
    timeout     = "5m"
  }

  # First deploy with releases on a server that is already running: put its configuration aside before the
  # uploads replace it — docker-load.sh keeps it as the release "initial", so the way back is complete.
  provisioner "remote-exec" {
    inline = [
      "set -eu",
      "if [ ! -f /root/releases ] && [ -f /root/docker-compose.yml ]; then umask 077; rm -rf /root/release-config/initial; mkdir -p /root/release-config/initial; cp /root/docker-compose.yml /root/release-config/initial/; if [ -f /root/.env ]; then cp /root/.env /root/release-config/initial/; fi; if [ -d /root/proxy ]; then cp -R /root/proxy /root/release-config/initial/proxy; fi; fi"
    ]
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

  # Upload the watchdog for unhealthy containers (script, service, timer).
  provisioner "file" {
    source      = "${path.module}/scripts/docker-restart-unhealthy.sh"
    destination = "/root/docker-restart-unhealthy.sh"
  }
  provisioner "file" {
    source      = "${path.module}/docker-restart-unhealthy.service"
    destination = "/etc/systemd/system/docker-restart-unhealthy.service"
  }
  provisioner "file" {
    source      = "${path.module}/docker-restart-unhealthy.timer"
    destination = "/etc/systemd/system/docker-restart-unhealthy.timer"
  }

  # Upload the proxy's nightly update (script, service, timer).
  provisioner "file" {
    source      = "${path.module}/scripts/docker-update-proxy.sh"
    destination = "/root/docker-update-proxy.sh"
  }
  provisioner "file" {
    source      = "${path.module}/docker-update-proxy.service"
    destination = "/etc/systemd/system/docker-update-proxy.service"
  }
  provisioner "file" {
    source      = "${path.module}/docker-update-proxy.timer"
    destination = "/etc/systemd/system/docker-update-proxy.timer"
  }

  # Upload .env file. From memory, not from a file resource: its content would be in the state.
  provisioner "file" {
    content     = local.env_file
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
      "mkdir -p /root/container-artifacts /root/proxy"
    ]
  }

  # The project's own steps after the start (migrations, cache warm-up): docker-load.sh runs them and puts the
  # previous release back if one fails.
  provisioner "file" {
    content     = "#!/bin/sh\nset -e\n${var.post_deploy_script}\n"
    destination = "/root/post-deploy.sh"
  }

  # Upload the proxy's files.
  provisioner "file" {
    source      = "${path.module}/.proxy/"
    destination = "/root/proxy"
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
      "chmod 644 /etc/systemd/system/docker-restart-unhealthy.service /etc/systemd/system/docker-restart-unhealthy.timer",
      "systemctl daemon-reload",
      "systemctl enable docker-compose",
      "chmod 644 /etc/systemd/system/docker-update-proxy.service /etc/systemd/system/docker-update-proxy.timer",
      "systemctl enable --now docker-restart-unhealthy.timer",
      "systemctl ${local.proxy_enabled ? "enable" : "disable"} --now docker-update-proxy.timer"
    ]
  }

  # Load Docker Containers
  provisioner "remote-exec" {
    inline = [
      "KEEP_RELEASES=${var.keep_releases} START_TIMEOUT=${var.start_timeout} ROLLING_SERVICES='${join(" ", local.proxy_services)}' sh /root/docker-load.sh"
    ]
  }
}
