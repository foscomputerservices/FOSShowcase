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
PATCH_DATE="$(date -u +%Y-%m-%d)"
BUILD="docker compose build --pull --build-arg PATCH_DATE=$PATCH_DATE"
echo "==> Building images (sequentially: server, client, nginx; patch date $PATCH_DATE)"
ssh "${SSH_OPTS[@]}" "$VM_HOST" "cd '$VM_PATH' && $BUILD server && $BUILD client && $BUILD nginx"

echo "==> Starting stack"
ssh "${SSH_OPTS[@]}" "$VM_HOST" "cd '$VM_PATH' && docker compose up -d"

echo "==> Container status"
ssh "${SSH_OPTS[@]}" "$VM_HOST" "cd '$VM_PATH' && docker compose ps"
