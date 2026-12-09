resource "null_resource" "docker_build" {
  triggers = {
    always_run = timestamp()
  }

  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    environment = {
      # absolute: the script changes folder, and a relative path ("./containers") no longer led anywhere
      CONTAINERS_FOLDER_PATH           = abspath(var.containers_folder)
      CONTAINERS_ARTIFACTS_FOLDER_PATH = abspath(local.container_artifacts_folder_path)
    }
    command = "sh ${path.module}/scripts/docker-build.sh"
  }
}

resource "null_resource" "docker_upload" {
  triggers = {
    always_run = timestamp()
  }

  depends_on = [
    null_resource.server_ready,
    null_resource.docker_build,
    # (mounted, not just attached: a deploy that starts first writes into the folder underneath)
    null_resource.volume_attachment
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

  # Alerts (var.alert_webhook) and scheduled jobs (var.schedules).
  provisioner "file" {
    source      = "${path.module}/scripts/alert.sh"
    destination = "/root/alert.sh"
  }
  provisioner "file" {
    content     = "${var.alert_webhook}\n"
    destination = "/root/alert-webhook"
  }
  provisioner "file" {
    source      = "${path.module}/scripts/docker-schedule.sh"
    destination = "/root/docker-schedule.sh"
  }
  provisioner "file" {
    content     = jsonencode(var.schedules)
    destination = "/root/schedules.json"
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
      "chmod 600 /root/.env /root/alert-webhook",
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

  # The proxy's files (only running with var.domains — the COMPOSE_FILE line in .env decides whether compose
  # uses them). Straight from memory: files beside the module would be shared by every instance of it.
  provisioner "file" {
    content     = local.proxy_compose
    destination = "/root/proxy/docker-compose.yml"
  }
  provisioner "file" {
    content     = local.caddyfile
    destination = "/root/proxy/Caddyfile"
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
      # With a volume, Docker starts only once it is mounted. The mount is "nofail" so that the server itself
      # always boots — without this, a boot where the volume came late or not at all started the containers
      # on the empty folder underneath, on the server's own disk.
      var.volume != null ? "mkdir -p /etc/systemd/system/docker.service.d && printf '[Unit]\\nRequiresMountsFor=/root/volume\\n' > /etc/systemd/system/docker.service.d/volume.conf" : "rm -f /etc/systemd/system/docker.service.d/volume.conf",
      "systemctl daemon-reload",
      "systemctl enable docker-compose",
      "chmod 644 /etc/systemd/system/docker-update-proxy.service /etc/systemd/system/docker-update-proxy.timer",
      "systemctl enable --now docker-restart-unhealthy.timer",
      "systemctl ${local.proxy_enabled ? "enable" : "disable"} --now docker-update-proxy.timer",
      "sh /root/docker-schedule.sh"
    ]
  }

  # Load Docker Containers
  provisioner "remote-exec" {
    inline = [
      "KEEP_RELEASES=${var.keep_releases} START_TIMEOUT=${var.start_timeout} ROLLING_SERVICES='${join(" ", local.proxy_services)}' sh /root/docker-load.sh"
    ]
  }
}
