# Single entrypoint for the platform. Both the workstation (by hand) and CI
# (via `make` in a workflow step) call these same targets.
#
# The container engine is chosen by who's calling, not hardcoded: podman on
# the workstation (no docker install there by design), docker in CI. Detected
# from GITHUB_ACTIONS, which every GitHub-hosted and self-hosted runner sets —
# override with ENGINE=docker|podman to force one. Everything still runs the
# same ansible-runner image either way, pulled from GHCR; only the local
# engine invoking it differs. Set RUNNER_LOCAL=1 to skip containers entirely
# and use a locally installed ansible-playbook instead (useful on
# 1972-console-1 itself, where it's already on PATH).

SHELL := /bin/bash
.DEFAULT_GOAL := help

ORG              ?= nineteenseventytwo
REGISTRY         ?= ghcr.io/$(ORG)
# :stable — the last version promoted from main, not necessarily what
# version.txt says on whatever's checked out right now. Override explicitly
# when testing a version bump on a branch:
#   ANSIBLE_RUNNER=ghcr.io/nineteenseventytwo/ansible-runner:1.2.3 make ...
#   ANSIBLE_RUNNER=ghcr.io/nineteenseventytwo/ansible-runner:latest make ...
ANSIBLE_RUNNER   ?= $(REGISTRY)/ansible-runner:stable
GHA_RUNNER       ?= $(REGISTRY)/gha-runner:$(shell cat images/gha-runner/version.txt)

# For `make image-ansible-runner`'s own build tag specifically, not for
# pulling-and-running — that stays pinned to version.txt regardless of what
# ANSIBLE_RUNNER resolves to. Tagging a fresh, unpublished, untested local
# build :stable would be a lie; GHA_RUNNER above already gets this right for
# gha-runner because it never floats to :stable in the first place.
ANSIBLE_RUNNER_BUILD_TAG ?= $(REGISTRY)/ansible-runner:$(shell cat images/ansible-runner/version.txt)

INVENTORY        ?= ansible/inventory/lab
BUILD_DIR        ?= build

# The engine follows *where you are*, not which target you ran: podman on the
# workstation, docker in CI and on 1972-console-1 (where podman isn't
# installed). Hardcoding it per target breaks Phase B, when you legitimately
# run deploy-nodes from the workstation before CI exists to run it for you.
ENGINE           ?= $(if $(GITHUB_ACTIONS),docker,$(if $(shell command -v podman 2>/dev/null),podman,docker))

# Automation keys, never a human one. Three keys, none ever transported:
#   mark-workstation      passphrase, humans typing `ssh`, never used here
#   ansible-workstation   no passphrase, workstation-launched containers (this)
#   ansible-console       no passphrase, generated on and never leaving
#                         1972-console-1; CI overrides SSH_KEY to point at it
# A passphrase on an automation key would have to be typed into a container
# with no TTY, which is why the agent-forwarding contortion this replaced
# existed at all. See bootstrap/ssh/README.md.
#
# Since the SSH CA cutover (2026-08-28, docs/plan/05-provisioning-
# completion-plan.md WP-3.1), this default doesn't authenticate on its own —
# authorized_keys is retired everywhere, only a Vault-signed certificate
# works now. Run `make sign-ws` first: it signs ansible-workstation-cert.pub
# (VAULT_TOKEN prompted for if unset), which SSH_CERT_MOUNT below picks up
# automatically. Same shape as CI's own ansible-console/sign-ci.sh pairing,
# just authenticated with a typed token instead of AppRole.
SSH_KEY          ?= $(HOME)/.ssh/ansible-workstation
KNOWN_HOSTS      ?= $(PWD)/ansible/files/known_hosts
SOPS_AGE_DIR     ?= $(if $(GITHUB_ACTIONS),$(RUNNER_TEMP)/age,$(HOME)/.config/sops/age)
# $(BUILD_DIR)/kubeconfig on a workstation, not ~/.kube/config: that is where
# `make kubeconfig` actually writes, so the default now matches the only
# supported way of obtaining one. It was $(HOME)/.kube/config, which meant
# every kubectl/helm target failed with a bare `statfs ...: no such file or
# directory` on a machine that had run `make kubeconfig` and had a perfectly
# good kubeconfig sitting in ./build. abspath at the mount site (below) makes
# the relative path work.
KUBECONFIG       ?= $(if $(GITHUB_ACTIONS),$(RUNNER_TEMP)/kube/config,$(BUILD_DIR)/kubeconfig)

# Two container shapes, because the credentials differ. Ansible targets need
# an SSH key and the age key; kubectl/helm targets need a kubeconfig and no
# SSH at all. Mounting the union would mean every `helm upgrade` also carried
# a key that can root every node, and would make a kubeconfig a hard
# prerequisite for targets that never touch the cluster.
#
# Mount the one SSH key we need, not all of ~/.ssh — that directory holds
# mark-workstation and every other private key on the machine, none of which
# a converge has any business being able to read.
#
# --user matches the image's default (ansible-runner runs as a non-root
# `ansible` user, not root), against whoever is actually invoking make: you,
# on the workstation, or the self-hosted runner's own service account on
# 1972-console-1 (deploy-cluster.yml, deploy-nodes.yml). Either way it's the
# same UID that owns /work and everything under $HOME being mounted in, so
# there's no bind-mount ownership mismatch to fight — a real concern on
# 1972-console-1's native Linux bind mounts, unlike Docker Desktop's more
# forgiving ones. The image's HOME is world-writable for exactly this: an
# arbitrary UID with no /etc/passwd entry still needs somewhere to put
# ~/.ansible/tmp.
# DOCKER_GID is unset (no-op) on the workstation, where whoever invokes make
# already owns the SSH key/age key files being mounted in. On the self-hosted
# runner it's the numeric gid of the host's docker group, set by
# deploy-nodes.yml/deploy-cluster.yml: the container that actually reads
# ansible-console is a sibling spawned over the shared docker socket from
# *inside* the containerized runner, not a process running as admin_user, so
# --user alone can't match ansible-console's owning uid — only group
# membership can. ansible-console is group:docker mode:0640 for exactly this
# (ansible/playbooks/20-cicd-host.yml).
DOCKER_USER = --user "$(shell id -u):$(shell id -g)" $(if $(DOCKER_GID),--group-add $(DOCKER_GID))

# Mounted only if it exists: a static key (mark-workstation, the pre-cutover
# ansible-workstation/ansible-console) has no companion cert and works
# unchanged. Once something has signed one — a human running sign.sh, or CI
# running sign-ci.sh first — SSH picks the cert up automatically just by
# finding it alongside the private key at this exact name; nothing else here
# has to know cert auth is happening at all.
# ?=, not := — CI overrides this. sign-ci.sh writes the cert into
# $RUNNER_TEMP rather than next to the key, because it runs inside the runner
# container where the key's directory isn't mounted; $RUNNER_TEMP is
# host-path-identical, so the sibling container this mounts into can actually
# see it. On a workstation the default is right: sign.sh puts the cert next to
# the key, where ssh finds it by name on its own.
SSH_CERT       ?= $(SSH_KEY)-cert.pub
SSH_CERT_MOUNT := $(if $(wildcard $(SSH_CERT)),-v $(SSH_CERT):/home/ansible/.ssh/id_ed25519-cert.pub:ro,)

CONTAINER_RUN = $(ENGINE) run --rm -i $(DOCKER_USER) \
	-v $(PWD):/work -w /work \
	-v $(SSH_KEY):/home/ansible/.ssh/id_ed25519:ro \
	$(SSH_CERT_MOUNT) \
	-v $(KNOWN_HOSTS):/home/ansible/.ssh/known_hosts:ro \
	-v $(SOPS_AGE_DIR):/home/ansible/.config/sops/age:ro \
	-e ANSIBLE_PRIVATE_KEY_FILE=/home/ansible/.ssh/id_ed25519 \
	-e ANSIBLE_CONFIG=/work/ansible/ansible.cfg \
	$(ANSIBLE_RUNNER)

# abspath, not $(KUBECONFIG) directly: docker/podman's -v only treats a source
# starting with / as a bind mount. Anything else — including a perfectly valid
# relative path like the one `make kubeconfig` itself writes to
# (./build/kubeconfig, per docs/03-cluster.md) — it reads as a *named volume*
# to create, and named volume names can't contain /, so this fails with
# "names must match [a-zA-Z0-9][a-zA-Z0-9_.-]*" rather than anything that
# reads like a path problem. This is now load-bearing rather than defensive:
# the workstation default *is* that relative path. abspath is a no-op on an
# already-absolute path, so CI's $(RUNNER_TEMP)/... is unaffected.
# $(BUILD_DIR)/helm/{config,cache} persist Helm's own state (repositories.yaml,
# the downloaded index) across separate $(HELM) invocations. Each line of a
# recipe is its own shell, so each one is a fresh `podman run --rm` — without
# this, `helm repo add` writes into a container filesystem that is gone the
# instant it exits, and the very next line's `helm repo update` finds no
# repositories at all. Read-write, not :ro like the kubeconfig mount above:
# these are the one thing in this macro that gets written to. Harmless as
# unused mounts on the $(KUBECTL)/$(KUBE_SH) targets that share this macro —
# neither reads nor writes Helm's state directories.
CONTAINER_RUN_KUBE = $(ENGINE) run --rm -i $(DOCKER_USER) \
	-v $(PWD):/work -w /work \
	-v $(abspath $(KUBECONFIG)):/home/ansible/.kube/config:ro \
	-v $(CURDIR)/$(BUILD_DIR)/helm/config:/home/ansible/.config/helm \
	-v $(CURDIR)/$(BUILD_DIR)/helm/cache:/home/ansible/.cache/helm \
	$(ANSIBLE_RUNNER)

# A bind-mount source that does not exist yet gets auto-created by the engine
# daemon, typically root-owned, regardless of --user — bootstrap-argocd's own
# `@mkdir -p` covered its own recipe, but every other target sharing
# CONTAINER_RUN_KUBE (argocd-sync-wait, apply-policy, verify-irsa) had no such
# line, so a fresh checkout could still auto-vivify these two directories as
# root on its first $(KUBECTL)/$(KUBE_SH) call. The next actions/checkout on
# the same self-hosted runner then fails trying to clean a workspace it does
# not own: "EACCES: permission denied, rmdir '.../build/helm'" — confirmed
# live on nineteenseventytwo-platform's own CI after argocd-sync-wait ran
# once. $(shell ...) here is a bare top-level call, evaluated once when make
# parses this file — before any target's recipe runs, regardless of which
# target was invoked — so the directories always exist with the invoking
# user's own ownership before the container engine ever gets a chance to.
$(shell mkdir -p $(BUILD_DIR)/helm/config $(BUILD_DIR)/helm/cache)

# Linting reads files and nothing else — no key, no kubeconfig, no network.
# ANSIBLE_CONFIG is still required even here: ansible-lint resolves
# roles_path relative to it, and without it every role import 404s as
# "role not found" rather than anything resembling a lint finding.
CONTAINER_RUN_PLAIN = $(ENGINE) run --rm -i $(DOCKER_USER) \
	-v $(PWD):/work -w /work \
	-e ANSIBLE_CONFIG=/work/ansible/ansible.cfg \
	$(ANSIBLE_RUNNER)

# RUNNER_LOCAL=1 runs the tools straight off PATH instead of through the
# image. Used on 1972-console-1, and by the lint workflow, which is on a
# GitHub-hosted runner with the tools pip-installed — pulling an arm64 image
# onto an amd64 runner to lint text files would be silly. Either way the
# command and its flags are defined once, here.
ifeq ($(RUNNER_LOCAL),1)
  ANSIBLE   = ANSIBLE_CONFIG=ansible/ansible.cfg ansible-playbook
  KUBE_SH   = sh -eu -c
  KUBECTL   = kubectl
  HELM      = helm
  LINT          = ANSIBLE_CONFIG=ansible/ansible.cfg
  LINT_NO_SOPS  = ANSIBLE_CONFIG=ansible/ansible.cfg ANSIBLE_VARS_ENABLED=host_group_vars
else
  ANSIBLE   = $(CONTAINER_RUN) ansible-playbook
  KUBE_SH   = $(CONTAINER_RUN_KUBE) sh -eu -c
  KUBECTL   = $(CONTAINER_RUN_KUBE) kubectl
  HELM      = $(CONTAINER_RUN_KUBE) helm
  LINT          = $(CONTAINER_RUN_PLAIN)
  LINT_NO_SOPS  = $(ENGINE) run --rm -i $(DOCKER_USER) \
	-v $(PWD):/work -w /work \
	-e ANSIBLE_CONFIG=/work/ansible/ansible.cfg \
	-e ANSIBLE_VARS_ENABLED=host_group_vars \
	$(ANSIBLE_RUNNER)
endif

# CHECK=1 turns any converge into a dry run. The workflows pass it through
# from their check_mode input so CI and a laptop spell it the same way.
CHECK_ARGS = $(if $(CHECK),--check --diff,)

# ARGS passes anything else through, e.g. a one-node, one-role converge:
#   make deploy-cluster ARGS="--tags prereqs --limit 1972-worker-1"
PLAYBOOK = $(ANSIBLE) -i $(INVENTORY) $(ARGS)

.PHONY: help
help: ## Show this help
	@awk 'BEGIN {FS = ":.*?## "} /^[a-zA-Z0-9_-]+:.*?## / {printf "  \033[36m%-22s\033[0m %s\n", $$1, $$2}' $(MAKEFILE_LIST)

# Guard, not a preference: deploy-cicd restarts dockerd and the runner stack on
# 1972-console-1. Run from a runner *on* that host, it kills the job partway
# through and you get a red tick with a half-applied change.
.PHONY: require-workstation
require-workstation:
	@test -z "$(GITHUB_ACTIONS)" || { \
	  echo "refusing to run from CI: this target restarts the runner host it would be running on"; \
	  echo "run it from the workstation instead"; exit 1; }

# --------------------------------------------------------------------------
# Prerequisites
# --------------------------------------------------------------------------

.PHONY: deps
deps: ## Verify local tooling is present
	@missing=0; \
	for t in $(ENGINE) sops age-keygen; do \
	  command -v $$t >/dev/null 2>&1 || { echo "missing: $$t"; missing=1; }; \
	done; \
	if [ "$(RUNNER_LOCAL)" = "1" ]; then \
	  for t in ansible-playbook kubectl helm; do \
	    command -v $$t >/dev/null 2>&1 || { echo "missing: $$t"; missing=1; }; \
	  done; \
	fi; \
	[ $$missing -eq 0 ] && echo "all prerequisites present"

# --------------------------------------------------------------------------
# Phase A — imaging and network
# --------------------------------------------------------------------------

.PHONY: bootstrap-render
bootstrap-render: ## Render cloud-init for one host. Usage: make bootstrap-render HOST=1972-master-1
	@test -n "$(HOST)" || { echo "HOST is required, e.g. HOST=1972-master-1"; exit 1; }
	bootstrap/cloud-init/render.sh "$(HOST)" "$(BUILD_DIR)/$(HOST)"

.PHONY: bootstrap-render-all
bootstrap-render-all: ## Render cloud-init for every host in the inventory
	@for h in 1972-console-1 1972-master-1 1972-worker-1 1972-worker-2; do \
	  bootstrap/cloud-init/render.sh "$$h" "$(BUILD_DIR)/$$h"; \
	done

.PHONY: known-hosts
known-hosts: ## Regenerate ansible/files/known_hosts from the live lab nodes
	bootstrap/ssh/scan-known-hosts.sh

# Post-cutover (docs/plan/05-provisioning-completion-plan.md WP-3.1),
# sign.sh is the only way onto a node interactively — this just removes the
# two things you'd otherwise type by hand every time. VAULT_ADDR defaults the
# same way every other target that talks to Vault does; VAULT_TOKEN is only
# prompted for if your shell doesn't already have one exported, so a session
# where you've already logged in once pays no extra cost. The prompt uses
# `read -s`, not `read`, so the token never lands in your shell history or
# this terminal's scrollback.
.PHONY: ssh-ws
ssh-ws: ## Sign a fresh cert and SSH to a node as yourself. Usage: make ssh-ws HOST=192.168.20.202
	@test -n "$(HOST)" || { echo "usage: make ssh-ws HOST=<ip>" >&2; exit 1; }
	@VAULT_ADDR="$${VAULT_ADDR:-https://vault.eightbitsaxlounge.com}"; \
	if [ -z "$$VAULT_TOKEN" ]; then \
	  read -r -s -p "Vault token: " VAULT_TOKEN; echo >&2; \
	fi; \
	VAULT_ADDR="$$VAULT_ADDR" VAULT_TOKEN="$$VAULT_TOKEN" bootstrap/ssh/sign.sh "$(HOST)"

# For deploy-nodes/deploy-cluster run *from a workstation*, not CI: sign_ci.sh
# covers ansible-console for CI's own containerized runs (AppRole, no human
# in the loop); this is the same gap for ansible-workstation, closed the same
# shape — sign, don't connect — but authenticated the way a human at a
# terminal actually can be, a typed Vault token, not a second AppRole
# credential sitting on a laptop for no real benefit over just asking. No
# HOST target: sign.sh with none signs and exits, which is exactly what a
# file waiting to be mounted into a container needs, not a shell.
.PHONY: sign-ws
sign-ws: ## Sign a fresh cert for ansible-workstation, for a workstation-run deploy-nodes/deploy-cluster
	@VAULT_ADDR="$${VAULT_ADDR:-https://vault.eightbitsaxlounge.com}"; \
	if [ -z "$$VAULT_TOKEN" ]; then \
	  read -r -s -p "Vault token: " VAULT_TOKEN; echo >&2; \
	fi; \
	VAULT_ADDR="$$VAULT_ADDR" VAULT_TOKEN="$$VAULT_TOKEN" \
	  VAULT_SSH_KEY="$(HOME)/.ssh/ansible-workstation" bootstrap/ssh/sign.sh

.PHONY: test-network
test-network: ## Run the VLAN 20 validation matrix (docs/01-network-validation.md)
	tests/network-check.sh

.PHONY: test-nodes
test-nodes: ## Assert every node matches the hardened baseline
	$(PLAYBOOK) ansible/playbooks/site.yml --check --diff

.PHONY: verify-default-deny
verify-default-deny: ## Assert every namespace has default-deny-all or is on the documented exemption list
	tests/verify-default-deny.sh

.PHONY: verify-limitrange
verify-limitrange: ## Assert every namespace has a LimitRange or is on the documented exemption list (ADR-0016)
	tests/verify-limitrange.sh

# Node reboots only - see "Applying node updates" in docs/07-runbooks.md.
# The ops scripts use the host's kubectl on a workstation, and the
# ansible-runner image's in CI: the self-hosted runner image has no kubectl.
OPS_KUBE = $(if $(GITHUB_ACTIONS),$(CONTAINER_RUN_KUBE),KUBECONFIG=$(abspath $(KUBECONFIG))) bash

.PHONY: maintenance-on maintenance-off maintenance-check
maintenance-on: ## Shed non-essential workloads (Argo CD paused) before node reboots
	$(OPS_KUBE) ops/node-maintenance.sh on
maintenance-off: ## Restore what maintenance-on shed, Argo CD last
	$(OPS_KUBE) ops/node-maintenance.sh off
maintenance-check: ## Every attached Longhorn volume healthy? (detached is fine)
	$(OPS_KUBE) ops/node-maintenance.sh check

# The scheduled version of the same procedure (.github/workflows/node-updates.yml).
# node-updates signs with sign-ci.sh, so it runs from CI; on a workstation,
# SIGN="make sign-ws" with VAULT_TOKEN exported does the same.
.PHONY: node-updates node-updates-check node-updates-step node-update node-static-pods
node-updates: ## Update and reboot every node in turn, workers first (the weekly round)
	bash ops/node-updates.sh round
node-updates-check: ## The weekly round's plumbing only: sign, SSH, apt in check mode
	bash ops/node-updates.sh check-round
# @: `order` is read by ops/node-updates.sh, so make must not echo the command.
node-updates-step: # One kubectl step of the round. Usage: STEP=drain NODE=1972-worker-1
	@$(OPS_KUBE) ops/node-updates.sh $(STEP) $(NODE)
node-update: ## apt upgrade and reboot ONE node. Usage: make node-update NODE=1972-worker-1 (drain it first)
	@test -n "$(NODE)" || { echo "NODE is required, e.g. NODE=1972-worker-1"; exit 1; }
	$(PLAYBOOK) ansible/playbooks/50-node-update.yml --limit $(NODE) $(CHECK_ARGS)
node-static-pods: ## Recreate a control plane's stuck static pods. Usage: make node-static-pods NODE=1972-master-1
	@test -n "$(NODE)" || { echo "NODE is required, e.g. NODE=1972-master-1"; exit 1; }
	$(PLAYBOOK) ansible/playbooks/50-node-update.yml --limit $(NODE) --tags static-pods

# Plain kubectl on the host, not $(KUBECTL) — port-forward binds a socket
# your browser needs to reach directly. Routed through the containerized
# wrapper, the bound port lives inside that container's network namespace
# instead, unreachable from localhost. Every other target here is a
# one-shot admin command; this one is a long-lived tunnel to your own
# machine, which is a different enough job to earn the exception.
.PHONY: port-forward
port-forward: ## Forward a Service to localhost for interactive testing. Usage: make port-forward NS=eightbitsaxlounge-dev SVC=eightbitsaxlounge-db-service PORT=5984 [LOCAL_PORT=5984]
	@test -n "$(NS)"   || { echo "NS is required, e.g. NS=eightbitsaxlounge-dev"; exit 1; }
	@test -n "$(SVC)"  || { echo "SVC is required, e.g. SVC=eightbitsaxlounge-db-service"; exit 1; }
	@test -n "$(PORT)" || { echo "PORT is required, e.g. PORT=5984"; exit 1; }
	KUBECONFIG=$(BUILD_DIR)/kubeconfig kubectl -n $(NS) port-forward \
	  svc/$(SVC) $(if $(LOCAL_PORT),$(LOCAL_PORT),$(PORT)):$(PORT)

# --------------------------------------------------------------------------
# Phase B — nodes and CI/CD
# --------------------------------------------------------------------------

.PHONY: ping
ping: ## Connectivity check against every inventory host
	$(CONTAINER_RUN) ansible -i $(INVENTORY) all -m ping

.PHONY: deploy-nodes
deploy-nodes: ## Converge all nodes to the hardened baseline (CHECK=1 for a dry run)
	$(PLAYBOOK) ansible/playbooks/10-bootstrap-nodes.yml $(CHECK_ARGS)

.PHONY: deploy-cicd
deploy-cicd: require-workstation ## Stand up the compose runner stack on 1972-console-1
	$(PLAYBOOK) ansible/playbooks/20-cicd-host.yml $(CHECK_ARGS)

.PHONY: images
images: image-ansible-runner image-gha-runner ## Build both container images locally (arm64)

# build-<name>.yml (via the reusable _build-image.yml) is the real publisher
# (docker/build-push-action, native arm64 hosted runner), triggered by a
# version.txt bump on a branch. These targets are for testing a Dockerfile
# change locally without pushing, from whichever side is calling.
.PHONY: image-ansible-runner
image-ansible-runner: ## Build the ansible-runner image locally
ifeq ($(ENGINE),docker)
	docker buildx build --platform linux/arm64 \
	  -t $(ANSIBLE_RUNNER_BUILD_TAG) images/ansible-runner --load
else
	podman build --platform linux/arm64 \
	  -t $(ANSIBLE_RUNNER_BUILD_TAG) images/ansible-runner
endif

.PHONY: image-gha-runner
image-gha-runner: ## Build the gha-runner image locally
ifeq ($(ENGINE),docker)
	docker buildx build --platform linux/arm64 \
	  -t $(GHA_RUNNER) images/gha-runner --load
else
	podman build --platform linux/arm64 \
	  -t $(GHA_RUNNER) images/gha-runner
endif

# --------------------------------------------------------------------------
# Phase C — cluster
# --------------------------------------------------------------------------

.PHONY: deploy-gpu-host
deploy-gpu-host: ## Prepare the PC's Linux boot to serve inference (CHECK=1 for a dry run)
	$(PLAYBOOK) ansible/playbooks/40-gpu-host.yml $(CHECK_ARGS)

.PHONY: deploy-cluster
deploy-cluster: ## kubeadm init, Cilium, join workers, default-deny (CHECK=1 for a dry run)
	$(PLAYBOOK) ansible/playbooks/30-cluster.yml $(CHECK_ARGS)

.PHONY: kubeconfig
kubeconfig: ## Fetch the admin kubeconfig from the control plane to ./build/kubeconfig
	@mkdir -p $(BUILD_DIR)
	$(PLAYBOOK) ansible/playbooks/30-cluster.yml --tags kubeconfig

.PHONY: remove-kube-proxy
remove-kube-proxy: ## One-time kube-proxy-replacement migration - see 30-cluster.yml's own comment before running this
	$(PLAYBOOK) ansible/playbooks/30-cluster.yml --tags kube-proxy-removal

.PHONY: etcd-metrics
etcd-metrics: ## One-time: expose etcd metrics on the node IP of an existing control plane - restarts etcd, see 30-cluster.yml
	$(PLAYBOOK) ansible/playbooks/30-cluster.yml --tags etcd-metrics

.PHONY: apiserver-memlimit
apiserver-memlimit: ## One-time: set GOMEMLIMIT on an existing apiserver - restarts it (~30-60s API outage), see 30-cluster.yml
	$(PLAYBOOK) ansible/playbooks/30-cluster.yml --tags apiserver-memlimit

.PHONY: bootstrap-argocd
bootstrap-argocd: ## Install Argo CD and hand it cluster/ via the app-of-apps
	# Same adopt-don't-wait pattern as Cilium (cluster/README.md): Argo CD's own
	# chart needs the Gateway API HTTPRoute kind to exist the moment it installs
	# (server.httproute.enabled in cluster/argocd/values.yaml), but that CRD is
	# normally installed *by* Argo CD itself, at sync wave -30, via
	# cluster/argocd/applications/00-gateway-api-crds.yaml — a cluster with no
	# CRDs and no Argo CD yet can't get there. Confirmed live on a from-scratch
	# cluster: `helm install argocd` fails outright, "no matches for kind
	# HTTPRoute ... ensure CRDs are installed first". --server-side, not plain
	# apply: these CRDs' schemas blow past the 262144-byte last-applied-
	# configuration annotation cap that client-side apply relies on — the exact
	# reason 00-gateway-api-crds.yaml's own Application already sets
	# ServerSideApply=true for this same file. The Application adopts this
	# release on its first sync, same as Cilium's — and --force-conflicts is
	# what lets this target survive that adoption and stay re-runnable; see
	# cluster/README.md#bootstrap-argocd-has-to-be-re-runnable-not-just-runnable
	$(KUBECTL) apply --server-side --force-conflicts \
	  -f cluster/gateway-api-crds/standard-install.yaml
	# controller.priorityClassName names this class; it must exist first
	$(KUBECTL) apply -f cluster/argocd/priorityclass.yaml
	$(HELM) repo add argo https://argoproj.github.io/argo-helm
	$(HELM) repo update argo
	$(HELM) upgrade --install argocd argo/argo-cd \
	  --namespace argocd --create-namespace \
	  --version $$(grep '^# chart:' cluster/argocd/values.yaml | awk '{print $$3}') \
	  --values cluster/argocd/values.yaml --wait
	$(KUBECTL) apply -f cluster/argocd/bootstrap/

.PHONY: argocd-sync
argocd-sync: ## Force Argo CD to reconcile now instead of waiting for the poll
	$(KUBECTL) -n argocd patch application platform \
	  --type merge -p '{"operation":{"sync":{"revision":"HEAD"}}}'

# Argo polls every 3 minutes. Nudging it and then waiting turns "the deploy
# finished" into something you can gate on, rather than a green tick that only
# means a commit landed. Lives here rather than inline in the workflow because
# it is work, not orchestration — and because you want to run it by hand too.
ARGOCD_SYNC_TIMEOUT ?= 60
.PHONY: argocd-sync-wait
argocd-sync-wait: ## Nudge Argo CD and block until the platform app is Synced/Healthy
	$(KUBE_SH) ' \
	  kubectl -n argocd patch application platform --type merge \
	    -p "{\"operation\":{\"sync\":{\"revision\":\"HEAD\"}}}"; \
	  for i in $$(seq 1 $(ARGOCD_SYNC_TIMEOUT)); do \
	    status=$$(kubectl -n argocd get application platform \
	      -o jsonpath="{.status.sync.status}/{.status.health.status}"); \
	    echo "platform: $$status"; \
	    [ "$$status" = "Synced/Healthy" ] && exit 0; \
	    sleep 15; \
	  done; \
	  echo "argocd did not reach Synced/Healthy in time" >&2; \
	  kubectl -n argocd get applications -o wide >&2; \
	  exit 1'

# The gha-runner image this runs from has no kubectl of its own - it shells
# out to a *sibling* ansible-runner container for anything that does, same
# reasoning as argocd-sync-wait just above. Every unique image reference
# across every running Pod, cluster-wide, one per line - image-vuln-scan.yml
# is the only current caller.
#
# Deliberately not filtered to --field-selector=status.phase=Running: tried
# it (2026-09-02) to stop CronJob history (successfulJobsHistoryLimit: 3)
# from contributing multiple retained completed pods across old image
# digests, but Prowler's own pods are *never* observed Running by a
# once-a-week enumeration - they run to completion in minutes, so the
# filtered list dropped Prowler from vulnerability scanning entirely rather
# than just deduplicating it. A scan blind spot is worse than the noise it
# was meant to fix, and image-vuln-scan.yml's own category (not this list)
# is what actually needed fixing for that noise - see its own commit.
.PHONY: list-running-images
# Running pods, plus the images of CronJobs that aren't suspended: a weekly
# job (gig-judge) is deployed even when nothing is running at scan time.
list-running-images: ## Print every unique deployed container image reference (running pods and active CronJobs), one per line
	@{ $(KUBECTL) get pods -A -o jsonpath='{range .items[*].spec.containers[*]}{.image}{"\n"}{end}'; \
	   $(KUBECTL) get cronjobs -A -o jsonpath='{range .items[?(@.spec.suspend!=true)].spec.jobTemplate.spec.template.spec.containers[*]}{.image}{"\n"}{end}'; \
	 } | sort -u

# Runs on the workstation, not through the ansible-runner image: it needs an
# `aws sso login` session from ~/.aws, and mounting that into a container to
# avoid writing three lines of Makefile would be the wrong trade. Same reasoning
# as bootstrap/ssh/scan-known-hosts.sh.
.PHONY: publish-oidc
publish-oidc: ## Publish the cluster's OIDC discovery documents to the public JWKS bucket
	@command -v aws >/dev/null || { echo "aws cli not found — this target runs on the workstation" >&2; exit 1; }
	@command -v kubectl >/dev/null || { echo "kubectl not found — this target runs on the workstation" >&2; exit 1; }
	KUBECONFIG=$(KUBECONFIG) bootstrap/oidc/publish-discovery.sh

# Proves the whole chain end to end: a pod gets a projected token, exchanges it
# at STS, and comes back with an assumed-role identity. Run it after the roles
# exist — a green result here is the only real evidence IRSA works, as opposed
# to each half looking correct on its own.
.PHONY: verify-irsa
verify-irsa: ## Assume an AWS role from inside the cluster and print the identity
	$(KUBE_SH) ' 	  kubectl -n vault get sa vault 	    -o jsonpath="{.metadata.annotations.eks\.amazonaws\.com/role-arn}" 	    | grep -q . || { echo "vault ServiceAccount carries no role-arn annotation" >&2; exit 1; }; 	  echo "annotation present"; 	  kubectl -n vault get pod -l app.kubernetes.io/name=vault 	    -o jsonpath="{.items[0].spec.containers[0].env}" 	    | grep -q AWS_ROLE_ARN || { echo "AWS_ROLE_ARN not injected — check the pod-identity-webhook pod" >&2; exit 1; }; 	  echo "webhook injection present"; 	  kubectl -n vault exec statefulset/vault -- vault status 2>&1 | grep -E "Sealed|Seal Type" || true '

.PHONY: apply-policy
apply-policy: ## Apply baseline policy and tenant namespaces (Argo owns these after bootstrap)
	$(KUBECTL) apply -f policy/
	$(KUBECTL) apply -f policy/tenants/

# --------------------------------------------------------------------------
# Lint
# --------------------------------------------------------------------------

.PHONY: lint
lint: lint-yaml lint-ansible lint-shell lint-helm lint-actions ## Run every linter

.PHONY: lint-yaml
lint-yaml:
	$(LINT) yamllint -c .yamllint --strict .

.PHONY: lint-ansible
lint-ansible:
	$(LINT) ansible-lint -c .ansible-lint

# ANSIBLE_VARS_ENABLED drops community.sops.sops for this one check. Loading
# group_vars otherwise means decrypting secrets.sops.yml, which would make an
# age key a prerequisite for answering "does the inventory parse" — and lint
# runs on pull requests, which is the last place a decryption key belongs.
.PHONY: lint-inventory
lint-inventory: ## Inventory parses and every host resolves
	$(LINT_NO_SOPS) ansible-inventory -i $(INVENTORY) --list --yaml > /dev/null

.PHONY: lint-shell
lint-shell:
	$(LINT) sh -c 'find bootstrap ops tests -name "*.sh" -print0 | xargs -0 -r shellcheck'

.PHONY: lint-helm
lint-helm: ## Render every pinned chart against its values file
	$(LINT) tests/helm-template-check.sh

# actionlint, not yamllint, is what catches a workflow GitHub will reject:
# yamllint only proves the file is YAML. An invalid `runs-on:`, a context used
# where it is not available, a typo'd `needs:` — all parse fine as YAML and all
# fail at dispatch as a 0s run with no jobs and no annotation to read.
# Confirmed live: `KUBECONFIG: ${{ runner.temp }}/...` in a job-level `env:`
# reached main through a fully green lint gate and broke image-vuln-scan.yml.
# No $(LINT) wrapper: this is a single static binary, and the ansible-runner
# image has no reason to carry it.
.PHONY: lint-actions
lint-actions: ## Check every workflow against what GitHub will actually accept
	@command -v actionlint >/dev/null || { \
	  echo "actionlint not found — https://github.com/rhysd/actionlint" >&2; exit 1; }
	actionlint

.PHONY: clean
clean: ## Remove rendered artefacts
	rm -rf $(BUILD_DIR)
