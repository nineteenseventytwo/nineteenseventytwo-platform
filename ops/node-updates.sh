#!/usr/bin/env bash
# The weekly update round: "Applying node updates" in docs/07-runbooks.md,
# run by .github/workflows/node-updates.yml every Sunday at 04:00 UTC.
#
#   ops/node-updates.sh round         # the whole round (make node-updates)
#   ops/node-updates.sh check-round   # sign, SSH and apt in check mode only
#
# Everything below `round` is the kubectl half, run through
# `make node-updates-step` so it gets kubectl from the ansible-runner image
# (the runner image has none). `round` interleaves it with the SSH half,
# ansible/playbooks/50-node-update.yml, and signs a fresh certificate before
# every SSH step: certificates last 5 minutes, and Vault itself moves while
# the workers drain. Findings: docs/07-runbooks.md.
set -euo pipefail

STATE=build/node-updates
SIGN=${SIGN:-bootstrap/ssh/sign-ci.sh}

log() { echo "node-updates: $*" >&2; }
die() { log "$*"; exit 1; }

# retry LIMIT EVERY CMD...: run CMD every EVERY seconds until it succeeds,
# giving up after LIMIT seconds.
retry() {
  local limit=$1 every=$2 waited=0
  shift 2
  until "$@"; do
    ((waited += every)) || true
    ((waited <= limit)) || return 1
    sleep "$every"
  done
}

# ---------------------------------------------------------------------------
# kubectl steps
# ---------------------------------------------------------------------------

# "NAME ROLE" per node, workers first and the control plane last.
order() {
  kubectl get nodes -l '!node-role.kubernetes.io/control-plane' \
    -o jsonpath='{range .items[*]}{.metadata.name} worker{"\n"}{end}'
  kubectl get nodes -l node-role.kubernetes.io/control-plane \
    -o jsonpath='{range .items[*]}{.metadata.name} control-plane{"\n"}{end}'
}

boot_id() {
  kubectl get node "$1" -o jsonpath='{.status.nodeInfo.bootID}' 2>/dev/null || true
}

drain() {
  local node=${1:?node}
  mkdir -p "$STATE"
  boot_id "$node" >"$STATE/$node.bootid"
  [[ -s "$STATE/$node.bootid" ]] || die "no boot ID for $node"
  kubectl drain "$node" --ignore-daemonsets --delete-emptydir-data --timeout=15m
}

# The boot ID changes only on a real reboot, so a node that never went down
# cannot pass for one that came back. While the control plane reboots the API
# is unreachable, and boot_id returns nothing until it answers again.
back() {
  local node=${1:?node}
  BEFORE=$(cat "$STATE/$node.bootid") NODE=$node
  retry 1200 15 rebooted || die "$node has not rebooted after 20m"
  log "$node rebooted"
  kubectl wait --for=condition=Ready "node/$node" --timeout=10m
  kubectl uncordon "$node"
}
rebooted() {
  local now
  now=$(boot_id "$NODE")
  [[ -n "$now" && "$now" != "$BEFORE" ]]
}

# The known failure after a control-plane reboot (docs/07-runbooks.md,
# "Control plane static pods stuck"): these never become Ready on their own.
# Non-zero here makes `round` run the documented fix.
control_plane() {
  local node=${1:?node} c
  for c in etcd kube-apiserver kube-controller-manager kube-scheduler; do
    kubectl -n kube-system wait --for=condition=Ready "pod/$c-$node" --timeout=5m || return 1
  done
}

# The runbook's step 1, waited for rather than run once: attached volumes
# rebuild a replica after each worker, and the next node must not go down
# until they have.
healthy() {
  retry 2400 30 quiet_check || {
    bash ops/node-maintenance.sh check || true
    die "not healthy after 40m"
  }
  log "every attached volume healthy, every federated pod has credentials"
}
quiet_check() {
  local out
  out=$(bash ops/node-maintenance.sh check 2>&1) && return 0
  log "not healthy yet: $(tail -n 2 <<<"$out" | tr '\n' ' ')"
  return 1
}

# After the round, and again from the workflow if the round failed. A node
# that is Ready but cordoned never went down (a failed drain or SSH step), so
# it goes back into service. The shed workloads return only when every node
# is Ready: restoring onto a cluster one node short is how worker-2 ran out
# of memory on 2026-10-31.
finish() {
  local node role notready=""
  while read -r node role <&3; do
    if [[ "$(kubectl get node "$node" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" != True ]]; then
      notready+=" $node"
    elif [[ "$(kubectl get node "$node" -o jsonpath='{.spec.unschedulable}')" == true ]]; then
      kubectl uncordon "$node"
    fi
  done 3< <(order)
  [[ -z "$notready" ]] ||
    die "not Ready:$notready. Leaving the shed workloads at 0; restore with make maintenance-off once it is back"
  bash ops/node-maintenance.sh off
}

# ---------------------------------------------------------------------------
# The round. Runs where make and the signer are: the self-hosted runner.
# ---------------------------------------------------------------------------

mk() { make --no-print-directory "$@"; }
step() { mk node-updates-step STEP="$1" NODE="${2:-}"; }

# Vault sits behind the Gateway in the cluster, so it can be unreachable for
# a few minutes while its pod moves off a drained worker.
sign() { retry 900 30 bash -c "$SIGN"; }

round() {
  local nodes node role
  nodes=$(step order)
  [[ -n "$nodes" ]] || die "no nodes listed. Is the API reachable?"
  log "order: $(awk '{printf "%s ", $1}' <<<"$nodes")"

  mk maintenance-on
  # fd 3, not stdin: the containers make starts run with -i and would read
  # the rest of the list.
  while read -r node role <&3; do
    echo "::group::$node"
    step healthy
    step drain "$node"
    sign
    mk node-update NODE="$node"
    step back "$node"
    if [[ "$role" == control-plane ]] && ! step control-plane "$node"; then
      log "$node: static pods stuck, recreating them"
      sign
      mk node-static-pods NODE="$node"
      step control-plane "$node" || die "$node: static pods still not Ready"
    fi
    step healthy
    echo "::endgroup::"
  done 3<<<"$nodes"
  step finish
}

# The plumbing without the reboots: signing, SSH, sudo and apt, every node in
# check mode. Nothing is shed, drained, installed or rebooted.
check_round() {
  local node role
  step healthy
  while read -r node role <&3; do
    log "$node ($role): check mode"
    sign
    mk node-update NODE="$node" CHECK=1
  done 3< <(step order)
}

case "${1:-}" in
  round) round ;;
  check-round) check_round ;;
  order) order ;;
  drain) drain "${2:-}" ;;
  back) back "${2:-}" ;;
  control-plane) control_plane "${2:-}" ;;
  healthy) healthy ;;
  finish) finish ;;
  *) die "usage: $0 round|check-round|order|drain NODE|back NODE|control-plane NODE|healthy|finish" ;;
esac
