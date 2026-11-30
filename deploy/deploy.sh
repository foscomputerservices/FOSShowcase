#!/bin/bash
set -euo pipefail

# Deliver secrets/certs/repo to the fos-showcase VM and (re)deploy the stack.
#
# Where the VM is, and how to reach it, is private network detail and is NOT
# in this public repo. It comes from $SRC_SECRETS/deploy.env (mode 600), next
# to the .env and ssl/ this script already delivers:
#
#   VM_HOST=user@vm-address          # required
#   JUMP_HOST=user@bastion-address   # optional; empty = connect directly
#   VM_PATH=/opt/fosshowcase         # optional
#
# The runbook (VM build, network rules, recovery) lives in the private ops repo.

SRC_SECRETS="${SRC_SECRETS:-$HOME/.foscs/fosshowcase}"   # canonical .env + ssl/ + deploy.env
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"

[ -f "$SRC_SECRETS/deploy.env" ] || { echo "Missing $SRC_SECRETS/deploy.env (VM_HOST, optional JUMP_HOST/VM_PATH)"; exit 1; }
# shellcheck disable=SC1091
. "$SRC_SECRETS/deploy.env"
: "${VM_HOST:?deploy.env must set VM_HOST}"
VM_PATH="${VM_PATH:-/opt/fosshowcase}"
JUMP_HOST="${JUMP_HOST:-}"
# Keepalives: the image builds run for many minutes over one SSH session. Without
# them a silently dropped connection leaves this script waiting forever after
# the remote build has finished (seen 2026-11-29), and the stack is never restarted.
SSH_KEEPALIVE="-o ServerAliveInterval=30 -o ServerAliveCountMax=4"
SSH_OPTS=(-o StrictHostKeyChecking=accept-new -o ServerAliveInterval=30 -o ServerAliveCountMax=4)
[ -n "$JUMP_HOST" ] && SSH_OPTS+=(-J "$JUMP_HOST")
SSH_CMD="ssh -o StrictHostKeyChecking=accept-new $SSH_KEEPALIVE${JUMP_HOST:+ -J $JUMP_HOST}"

# Cert/key filenames MUST match nginx.conf's hardcoded paths
# (ssl_certificate foscomputerservices.com.crt / ssl_certificate_key foscomputerservices.com.key).
# The reissued SAN cert must keep these exact names or nginx won't start.
[ -f "$SRC_SECRETS/.env" ] || { echo "Missing $SRC_SECRETS/.env"; exit 1; }
[ -f "$SRC_SECRETS/ssl/foscomputerservices.com.crt" ] || { echo "Missing cert in $SRC_SECRETS/ssl"; exit 1; }
[ -f "$SRC_SECRETS/ssl/foscomputerservices.com.key" ] || { echo "Missing key in $SRC_SECRETS/ssl"; exit 1; }

echo "==> Ensuring remote path"
ssh "${SSH_OPTS[@]}" "$VM_HOST" "sudo mkdir -p '$VM_PATH' && sudo chown \$(id -un) '$VM_PATH'"

echo "==> Syncing repo (excluding build/vcs/secrets)"
rsync -az --delete \
  --exclude '.git' --exclude '.build' --exclude 'Build' --exclude '.swiftpm' \
  --exclude 'ssl' --exclude '.env' --exclude 'ssl.zip' --exclude 'logs' \
  -e "$SSH_CMD" \
  "$REPO_ROOT/" "$VM_HOST:$VM_PATH/"

echo "==> Delivering secrets + certs (mode 600)"
rsync -az -e "$SSH_CMD" "$SRC_SECRETS/.env" "$VM_HOST:$VM_PATH/.env"
rsync -az -e "$SSH_CMD" "$SRC_SECRETS/ssl/" "$VM_HOST:$VM_PATH/ssl/"
ssh "${SSH_OPTS[@]}" "$VM_HOST" "chmod 600 $VM_PATH/.env && chmod 600 $VM_PATH/ssl/*.key"

# Everything below runs on the VM as ONE remote script, in this order:
#
#   1. build     the images, one at a time, freeing disk first when it is low
#   2. smoke     start the new server + client beside the live ones and check
#                that the page renders; a failure stops here, site untouched
#   3. switch    `docker compose up -d`, reload nginx, check the live site
#
# Build the images ONE AT A TIME. The VM is small (2 vCPUs / 4 GB); `up --build`
# compiles both Swift apps in parallel and each release build spawns ~1.6 GB
# swift-frontend processes, so the kernel OOM-killer took the build (and sshd)
# out on 2026-11-01. Sequential builds fit; the swap of running containers is
# still a single `up -d` at the end.
#
# Every deploy must pick up current OS security patches inside the images:
#   --pull       fetches the newest base images (ubuntu:noble, nginx, swift)
#                instead of reusing whatever the VM pulled last time.
#   PATCH_DATE   is declared just above the `apt-get dist-upgrade` step of each
#                run image. Docker reuses a cached step until its inputs change,
#                so passing today's date reruns the patch step once a day while
#                leaving the slow Swift compile stage cached.
#
# Disk: before each build, if free space is below MIN_FREE_GB, the Docker build
# cache is dropped. That costs a recompile; a full disk costs the site. On
# 2026-11-30 a build filled the disk to 90%.
#
# Measured on the 28 GB VM with Swift 6.4.2: ONE app's build takes about 9 GB
# (14 GB free before, 5 GB after). The cache for both apps does not fit, so on
# this disk the cache is dropped after every Swift build and each deploy is a
# full recompile (about 20 minutes). A larger VM disk would let the compile
# stage stay cached; raise nothing here, just grow the disk.
#
# Smoke test: CI never starts the server, so an image that builds but cannot
# start is invisible until it replaces the running site. On 2026-11-30 the
# Swift 6.4 images built cleanly and aborted at startup (missing resource
# bundles). The new server and client are therefore started first as a
# separate compose project with no published ports, and the page must render
# through them before the live stack is touched.
PATCH_DATE="$(date -u +%Y-%m-%d)"
MIN_FREE_GB="${MIN_FREE_GB:-10}"
SMOKE_PATH="${SMOKE_PATH:-/}"   # page requested from the new client; override only to test the failure path

# shellcheck disable=SC2029  # the arguments are meant to expand on this side
REMOTE_LOG="$(mktemp)"
trap 'rm -f "$REMOTE_LOG"' EXIT
ssh "${SSH_OPTS[@]}" "$VM_HOST" "bash -s -- $(printf '%q ' "$VM_PATH" "$PATCH_DATE" "$MIN_FREE_GB" "$SMOKE_PATH")" <<'REMOTE' | tee "$REMOTE_LOG"
set -euo pipefail
VM_PATH="$1"; PATCH_DATE="$2"; MIN_FREE_GB="$3"; SMOKE_PATH="$4"
cd "$VM_PATH"

SMOKE_PROJECT="fosshowcase-smoke"
CLIENT_PORT=8082   # the port the client container listens on (docker-compose.yml `expose`)
BUILD=(docker compose build --pull --build-arg "PATCH_DATE=$PATCH_DATE")

free_gb() { df -BG --output=avail / | tail -1 | tr -dc '0-9'; }

ensure_space() {
    local free
    free="$(free_gb)"
    if [ "$free" -lt "$MIN_FREE_GB" ]; then
        echo "    ${free} GB free, below ${MIN_FREE_GB} GB: dropping the Docker build cache"
        docker builder prune -af >/dev/null
        docker image prune -f >/dev/null
        echo "    $(free_gb) GB free now"
    fi
}

container_ip() {
    docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$1"
}

smoke_down() {
    docker compose -p "$SMOKE_PROJECT" down --remove-orphans >/dev/null 2>&1 || true
}

echo "==> Building images (sequentially: server, client, nginx; patch date $PATCH_DATE; $(free_gb) GB free)"
for service in server client nginx; do
    ensure_space
    "${BUILD[@]}" "$service"
done

echo "==> Smoke test: starting the new server + client beside the live stack"
trap smoke_down EXIT
smoke_down
docker compose -p "$SMOKE_PROJECT" up -d --no-build server client

smoke_client="$(docker compose -p "$SMOKE_PROJECT" ps -q client)"
smoke_server="$(docker compose -p "$SMOKE_PROJECT" ps -q server)"
smoke_page="$(mktemp)"
smoke_fail=""
code=""
for _ in $(seq 1 30); do
    ip="$(container_ip "$smoke_client" || true)"
    if [ -n "$ip" ]; then
        code="$(curl -s -m 5 -o "$smoke_page" -w '%{http_code}' "http://$ip:$CLIENT_PORT$SMOKE_PATH" || true)"
        [ "$code" = 200 ] && break
    fi
    sleep 2
done

# The client renders the page from a ViewModel it fetches from the server, so a
# 200 with a complete document exercises both new images end to end.
[ "$code" = 200 ] || smoke_fail="new client answered '${code:-nothing}' for $SMOKE_PATH, expected 200"
if [ -z "$smoke_fail" ] && ! grep -q '</html>' "$smoke_page"; then
    smoke_fail="new client returned 200 but the page is not a complete HTML document"
fi
for c in "$smoke_server" "$smoke_client"; do
    state="$(docker inspect -f '{{.State.Running}} {{.RestartCount}}' "$c" 2>/dev/null || echo 'gone')"
    [ "$state" = "true 0" ] || smoke_fail="${smoke_fail:+$smoke_fail; }container $(docker inspect -f '{{.Name}}' "$c" 2>/dev/null || echo "$c") is not running cleanly ($state)"
done

if [ -n "$smoke_fail" ]; then
    echo "!!  Smoke test FAILED: $smoke_fail"
    echo "!!  The live stack has NOT been changed. Logs from the new containers:"
    docker compose -p "$SMOKE_PROJECT" logs --tail 40 server client 2>&1 | sed 's/^/    /' || true
    rm -f "$smoke_page"
    exit 1
fi

new_bytes="$(wc -c < "$smoke_page" | tr -d ' ')"
live_bytes="n/a"
live_client="$(docker compose ps -q client 2>/dev/null || true)"
if [ -n "$live_client" ]; then
    live_ip="$(container_ip "$live_client" || true)"
    [ -n "$live_ip" ] && live_bytes="$(curl -s -m 5 "http://$live_ip:$CLIENT_PORT/" | wc -c | tr -d ' ')"
fi
echo "    passed: new page is $new_bytes bytes (live page: $live_bytes bytes)"
rm -f "$smoke_page"
smoke_down
trap - EXIT

echo "==> Starting stack"
docker compose up -d

# nginx resolves the names `client` and `server` once, when it loads its
# configuration. `up -d` recreates those two containers, and they can come back
# with each other's addresses; nginx is only recreated when its own image
# changed. On 2026-11-30 a deploy replaced both apps, left nginx running, and
# the site answered 502 until nginx was reloaded. A reload re-resolves the
# names without dropping connections, so do it on every deploy.
echo "==> Reloading nginx and checking the live site"
live_code=""
for _ in $(seq 1 30); do
    # </dev/null: this script itself arrives on stdin (`bash -s`). `exec` reads
    # stdin, and without the redirect it swallows the rest of the script, which
    # then ends here silently with exit 0.
    docker compose exec -T nginx nginx -s reload </dev/null >/dev/null 2>&1 || true
    sleep 2
    live_code="$(curl -sk -m 5 -o /dev/null -w '%{http_code}' \
        --resolve foscomputerservices.com:443:127.0.0.1 "https://foscomputerservices.com$SMOKE_PATH" || true)"
    [ "$live_code" = 200 ] && break
done
if [ "$live_code" != 200 ]; then
    echo "!!  The live site answered '${live_code:-nothing}' through nginx after the switch."
    echo "!!  THE SITE MAY BE DOWN. nginx's recent errors:"
    docker compose logs --tail 20 nginx 2>&1 | sed 's/^/    /' || true
    exit 1
fi
echo "    live site answers 200 through nginx"
docker image prune -f >/dev/null

echo "==> Container status ($(free_gb) GB free)"
docker compose ps
echo "==> Deploy complete"
REMOTE

# "Deploy complete" is the last line the remote script prints. If it is missing
# the script was cut short without an error (seen 2026-11-30, when a command
# swallowed the rest of the script from stdin). Treat that as a failed deploy.
if ! grep -q '^==> Deploy complete$' "$REMOTE_LOG"; then
    echo "!!  The remote script did not reach its end. Check the site and the containers."
    exit 1
fi
