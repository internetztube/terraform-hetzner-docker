#!/bin/bash
# Real test of the rolling start behind the proxy against the local Docker engine: a web service behind Caddy
# (the reverse_proxy block the module generates), requests ten times a second while a new image is deployed and
# while a broken one is. Not one request may fail, and the broken deploy must leave the old container running.
# Needs a running Docker engine and port 18089. Usage: sh tests/rolling.sh
set -eu
MOD="$(cd "$(dirname "$0")/.." && pwd)"; T="$(mktemp -d)"
mkdir -p "$T/container-artifacts" "$T/bin" "$T/build" "$T/proxy"
cp "$MOD/scripts/docker-load.sh" "$MOD/scripts/docker-rollback.sh" "$T/"
# the server has python-yq; this machine's yq speaks another dialect — the volume-folder step is not under test
printf '#!/bin/sh\nexit 0\n' > "$T/bin/yq"; chmod +x "$T/bin/yq"
export PATH="$T/bin:$PATH" DEPLOY_ROOT="$T" START_TIMEOUT=30 KEEP_RELEASES=3 ROLLING_SERVICES=web

cat > "$T/docker-compose.yml" <<'YML'
services:
  web:
    image: mtroll:latest
    restart: always
    environment:
      AWKWARD: 'a "quote" and a back\slash' # in compose's JSON: \" and \\ (the server's sh echo ate them)
  proxy:
    image: caddy:2
    restart: always
    ports:
      - "18089:80"
    volumes:
      - ./proxy:/etc/caddy:ro
YML
cat > "$T/proxy/Caddyfile" <<'CADDY'
:80 {
	reverse_proxy {
		dynamic a {
			name web
			port 8080
			refresh 2s
		}
		lb_try_duration 10s
		fail_duration 5s
	}
}
CADDY

build() { # $1 = marker, $2 = command
  printf 'FROM busybox:1.36\nRUN mkdir /www && echo %s > /www/index.html\nCMD %s\n' "$1" "$2" > "$T/build/Dockerfile"
  docker build -q -t mtroll:latest "$T/build" > /dev/null
  docker save -o "$T/container-artifacts/mtroll.tar" mtroll:latest
}
SERVE='["httpd","-f","-p","8080","-h","/www"]'
ver() { curl -s --max-time 5 http://localhost:18089/ || echo none; }
check() { if [ "$2" = "$3" ]; then echo "ok   $1: $2"; else echo "FAIL $1: got '$2', want '$3'"; FAILED=1; fi; }
FAILED=0

build v1 "$SERVE"; sh "$T/docker-load.sh" > "$T/log1" 2>&1
for i in $(seq 1 20); do [ "$(ver)" = "v1" ] && break; sleep 1; done
check "deploy 1 answers through the proxy" "$(ver)" v1
first="$(docker compose -f "$T/docker-compose.yml" ps -q web)"

( while :; do curl -s -o /dev/null -w '%{http_code}\n' --max-time 15 http://localhost:18089/ >> "$T/codes" || echo 000 >> "$T/codes"; sleep 0.1; done ) &
LOOP=$!
sleep 2

build v2 "$SERVE"; sh "$T/docker-load.sh" > "$T/log2" 2>&1
check "deploy 2 answers" "$(ver)" v2
check "deploy 2 was a rolling start" "$(grep -c 'Rolling web: done' "$T/log2")" 1
second="$(docker compose -f "$T/docker-compose.yml" ps -q web)"
check "one web container after the rolling start" "$(echo "$second" | grep -c .)" 1
[ "$second" != "$first" ] && echo "ok   it is a new container" || { echo "FAIL still the old container"; FAILED=1; }
sleep 1

build v3 '["sh","-c","exit 1"]'
if sh "$T/docker-load.sh" > "$T/log3" 2>&1; then echo "FAIL broken deploy returned 0"; FAILED=1; else echo "ok   broken deploy exits non-zero"; fi
check "old container kept running" "$(docker compose -f "$T/docker-compose.yml" ps -q web)" "$second"
check "still answers v2" "$(ver)" v2
sleep 2

kill "$LOOP" 2>/dev/null || true; wait "$LOOP" 2>/dev/null || true
total="$(grep -c . "$T/codes")"; failed="$(grep -vc '^200$' "$T/codes" || true)"
echo "requests during the three deploys: $total, not 200: $failed"
check "no failed request" "$failed" 0

docker compose -f "$T/docker-compose.yml" down -t 1 > /dev/null 2>&1
docker image ls --format '{{.Repository}}:{{.Tag}}' mtroll | xargs docker rmi > /dev/null 2>&1 || true
[ "$FAILED" = "0" ] && echo "ALL OK" || { echo "FAILED — logs in $T"; exit 1; }
