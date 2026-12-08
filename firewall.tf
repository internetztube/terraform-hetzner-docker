resource "hcloud_firewall" "ssh" {
  name = "${var.name}-ssh"
  rule {
    direction = "in"
    protocol  = "icmp"
    source_ips = [
      "0.0.0.0/0",
      "::/0"
    ]
  }

  rule {
    direction = "in"
    protocol  = "tcp"
    port      = "22"
    source_ips = [
      "0.0.0.0/0",
      "::/0"
    ]
  }

  # the proxy's ports (443/udp: HTTP/3), only with domains
  dynamic "rule" {
    for_each = local.proxy_enabled ? ["tcp:80", "tcp:443", "udp:443"] : []
    content {
      direction = "in"
      protocol  = split(":", rule.value)[0]
      port      = split(":", rule.value)[1]
      source_ips = [
        "0.0.0.0/0",
        "::/0"
      ]
    }
  }
}
