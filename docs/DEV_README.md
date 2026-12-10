# Medik8s Development Environment

A shared, consistent development environment for all medik8s operators.

This directory provides two shared Makefile includes:
- **dev.mk** — Local development targets (Kind cluster, deploy, simulate failures)
- **olm.mk** — OLM deployment targets (build, push to ttl.sh, install via operator-sdk)

## Quick Start

For shared or private raw Block devices on Kind, see [Kind block storage](../dev/kind-block.md).
Block devices require `KIND_BLOCK_STORAGE=true`.
The default mode shares one device across two workers.
`KIND_BLOCK_MODE=per-node` provides separate RWO Block devices for at least three workers.
RWO replacement Pods require explicit PV reclamation.
`KIND_BLOCK_MODE=per-node-rwx` uses CSI to provide separate RWX Block volumes with automatic claim replacement.
Private modes require Linux and a local rootful engine.
On macOS, the shared setup scripts run the Block fixtures inside a rootful Podman Machine.

```bash
# One-time: add the dev environment snippet to your operator's Makefile
# (see Setup section below for options)

make dev-setup          # Create Kind cluster
make dev-deploy         # Build and deploy operator
make dev-describe       # Verify everything is running
make dev-simulate-failure && kubectl get nodes -w  # Test remediation
make dev-recover        # Restore cluster
make dev-undeploy       # Remove operator
make dev-teardown       # Destroy Kind cluster (Kind only)
```

### Full Walkthrough (NHC + SNR)

This walks through the complete remediation flow: deploy both operators,
simulate a node failure, and watch NHC trigger SNR to remediate it.

```bash
# 1. Deploy SNR (creates Kind cluster on first run)
pushd self-node-remediation
make dev-setup
make dev-deploy
popd

# 2. Deploy NHC (auto-creates NodeHealthCheck CR linking to SNR)
pushd node-healthcheck-operator
make dev-deploy
popd

# 3. Verify everything is running
make dev-wait
make dev-describe

# 4. Simulate a node failure
make dev-simulate-failure

# 5. Watch the remediation flow (run in separate terminals)
kubectl get nodes -w
kubectl get selfnoderemediation -A -w
make dev-events

# 6. Debug if needed
make dev-logs                          # tail operator logs
make dev-describe                      # full resource summary
make dev-summary                       # remediation flow timeline
make dev-shell                         # shell into a worker node

# 7. Recover all workers
make dev-recover

# 8. Clean up
make dev-undeploy       # from each operator directory, removes the operator
make dev-teardown       # destroys the Kind cluster (Kind only)
```

## Prerequisites

- [Go](https://go.dev/doc/install) (version matching the operator's go.mod)
- [Kind](https://kind.sigs.k8s.io/docs/user/quick-start/#installation) (v0.22.0+, for K8s 1.29+ compatibility)
- [kubectl](https://kubernetes.io/docs/tasks/tools/) or [oc](https://mirror.openshift.com/pub/openshift-v4/clients/ocp/latest/)
- [Docker](https://docs.docker.com/get-docker/) or [Podman](https://podman.io/getting-started/installation)
- `curl` (used to download pinned OLM test tools)

### System limits

The setup script checks inotify limits and exits with an error if they are too low (auto-fixes when running as root). Fix manually before running `make dev-setup`:

```bash
sudo sysctl -w fs.inotify.max_user_instances=8192
sudo sysctl -w fs.inotify.max_user_watches=524288
```

To make persistent, add to `/etc/sysctl.d/99-kind.conf`:
```ini
fs.inotify.max_user_instances=8192
fs.inotify.max_user_watches=524288
```

### Podman rootless setup

Rootless podman requires `cpuset` cgroup delegation for Kind worker nodes. Without it, kubelet cannot start inside the containers. The setup script detects this and prints instructions.

```bash
sudo mkdir -p /etc/systemd/system/user@.service.d
sudo tee /etc/systemd/system/user@.service.d/delegate.conf << "EOF"
[Service]
Delegate=cpu cpuset io memory pids
EOF
sudo systemctl daemon-reload
```

**You must log out and log back in** for the changes to take effect. After that, all commands work without `sudo`.

## Setup

Add the following snippet at the end of your operator's Makefile:

```makefile
# Shared dev environment
# Uses a local sibling checkout if available (e.g. ../tools),
# otherwise downloads the tools repo into .tools/ on first dev-* target use.
#
# IMPORTANT: Do NOT use $(shell git clone ...) here — $(shell) executes at
# Makefile parse time, so any make invocation (make build, make test, make help)
# would trigger a git clone. The dev-% fallback rule below is lazy: the clone
# only runs when a dev-* target is actually invoked.
TOOLS_DIR ?= $(shell cd .. && pwd)/tools
DEV_MK := $(TOOLS_DIR)/dev/dev.mk
ifeq ($(wildcard $(DEV_MK)),)
  TOOLS_DIR := $(shell pwd)/.tools
  DEV_MK := $(TOOLS_DIR)/dev/dev.mk
endif
-include $(DEV_MK)
ifeq ($(wildcard $(DEV_MK)),)
dev-%:
	@echo "Downloading medik8s/tools into $(TOOLS_DIR)..."
	@if [ -d $(TOOLS_DIR) ]; then \
		if [ -f $(TOOLS_DIR)/.managed-by-makefile ]; then \
			echo "  Removing stale $(TOOLS_DIR)..."; rm -rf $(TOOLS_DIR); \
		else \
			echo "Error: $(TOOLS_DIR) exists but was not created by this Makefile (missing .managed-by-makefile sentinel)."; \
			echo "       Remove it manually or set TOOLS_DIR to a valid medik8s/tools checkout."; exit 1; \
		fi; \
	fi
	@git clone --depth 1 https://github.com/medik8s/tools.git $(TOOLS_DIR)
	@touch $(TOOLS_DIR)/.managed-by-makefile
	@test -f $(DEV_MK) || { echo "Error: $(DEV_MK) not found after clone."; exit 1; }
	@$(MAKE) $@
endif
```

Add `.tools/` to your `.gitignore`:
```bash
echo '.tools/' >> .gitignore
```

To update the downloaded copy, delete it and re-run:
```bash
rm -rf .tools && make dev-help
```

All `dev-*` targets are now available.

## What It Creates

- **1 control-plane + 3 worker nodes** (SNR needs 2+ workers for peer health, 3 enables storm simulation; use `KIND_HA=true` for 3 CP + 3 workers)
- **Worker labels** (`node-role.kubernetes.io/worker`)
- **softdog** kernel module on workers (for SNR/SBR watchdog testing)
- **Namespaces**: `medik8s-system` (privileged PSA) and `medik8s-leases` for shared resources
- **cert-manager** (required for operator webhook TLS certificates)
- **inotify limits** increased automatically when running as root
- **OLM** (if operator-sdk is available; uses `operator-sdk olm install` which installs OLM v0 — OLM v1 requires separate setup)

On macOS, the Block fixture wrapper installs Operator SDK in Podman Machine when setup includes OLM.

### Optional add-ons (via environment variables)

`dev-setup` supports opt-in extensions for operators that need additional cluster infrastructure:

| Variable | Default | Description |
|----------|---------|-------------|
| `SETUP_NFS_RWX` | `false` | Install `csi-driver-nfs` + in-cluster NFS server and expose a `nfs-csi` RWX StorageClass. Required for SBR filesystem-mode e2e tests. The `nfsd` kernel module must be loaded on the host before `dev-setup` runs (`sudo modprobe nfsd nfs`). |
| `SETUP_NULL_DEVICE_WATCHDOG` | `false` | Replace each Kind node's `/dev/watchdog` with a per-node null-backed char device (`mknod c 1 3`). Required for SBR multi-node e2e: the real softdog device is single-open, so only one node's agent can hold it at a time; the null device lets every agent hold its own watchdog concurrently. |
| `SETUP_DOCKER_SOCKET` | `false` | Bind-mount `/var/run/docker.sock` from the host into the control-plane Kind node at cluster-creation time. Required for FAR fence_kind e2e: the manager pod running on the control-plane node uses the socket to power-cycle worker containers via `fence_kind`. Must be set on the first `dev-setup` run (cluster must be recreated if not set originally). |
| `SETUP_MDR_MOCK` | `false` | Have `dev-setup` call `kind_mdr.py prepare` to install Machine/MachineSet CRDs from `MDR_CRD_DIR`, wait for them to be established, and create linked worker fixtures. Requires one control plane; does not start the replacement watcher. |
| `MDR_CRD_DIR` | unset | Directory containing `0000_10_machine-api_01_{machines,machinesets}-Default.crd.yaml`, normally MDR's vendored OpenShift API manifests. Required when `SETUP_MDR_MOCK=true`. |

Example — SBR e2e setup:
```bash
sudo modprobe nfsd nfs   # load kernel NFS server module first
SETUP_NFS_RWX=true SETUP_NULL_DEVICE_WATCHDOG=true make dev-setup
```

Re-running `make dev-setup` on an existing cluster is safe — it re-applies configuration without recreating.

**Note:** Each operator deploys into its own namespace (e.g. `self-node-remediation`, `node-healthcheck-operator-system`) as defined in its kustomization files (either `config/default/kustomization.yaml` or a component/patch kustomization). The `dev-deploy` target automatically creates cert-manager certificates, patches the deployment to mount webhook TLS secrets, and waits for the deployment to become ready. If NHC and a remediator (SNR, FAR, or MDR) are both deployed, it also creates a NodeHealthCheck CR linking them.

## Source-to-OLM and upgrade catalogs

The same `dev.mk` include can build temporary operator, operand, bundle, and file-based catalog images for CI or an external cluster. Product-specific bundle metadata remains owned by each operator Makefile. If `config/manifests/ocp` exists, `bundle-build-ocp` is used automatically; otherwise the default is `bundle-build`.

The shared targets download pinned `operator-sdk` and `opm` binaries into `bin/dev-olm`. Bundle generation runs directly in the operator checkout. An agent Dockerfile matching `cmd/*agent*/Dockerfile` is built, pushed, and supplied as `AGENT_IMG`; this covers Storage Based Remediation.

```bash
# Build and push the source operator and bundle to ttl.sh.
DEV_REGISTRY=ttl.sh make dev-olm-build-push

# Build and push a catalog connecting the latest released bundle to this source.
DEV_REGISTRY=ttl.sh make dev-olm-catalog-push \
  PREVIOUS_VERSION=0.12.1 \
  DEV_OLM_PREVIOUS_BUNDLE_IMAGE=registry.redhat.io/workload-availability/node-healthcheck-operator-bundle:v0.12.1

# Install, upgrade, or remove a temporary bundle on the current cluster.
DEV_REGISTRY=ttl.sh make dev-olm-deploy
DEV_REGISTRY=ttl.sh make dev-olm-upgrade
make dev-olm-undeploy
```

The catalog target renders both bundle images and uses their actual FBC bundle names to construct the channel. Set `DEV_OLM_EXTRA_BUILD_TARGETS` for other operator-owned build targets, or override `DEV_OLM_BUNDLE_BUILD_TARGET` when an operator uses a different product bundle target.

NHC's product bundle references separately released console-plugin and must-gather images. Supply both as digest pullspecs; the target rejects NHC builds that rely on version-tag defaults:

```bash
CONSOLE_PLUGIN_IMAGE=quay.io/example/console@sha256:... \
MUST_GATHER_IMAGE=quay.io/example/must-gather@sha256:... \
DEV_REGISTRY=ttl.sh make dev-olm-build-push
```

`dev-olm-deploy` labels the Self Node Remediation namespace for privileged workloads before installation. Override `DEV_OLM_OPERATOR_NAMESPACE`, `DEV_OLM_INSTALL_MODE`, or `DEV_OLM_SECURITY_CONTEXT_CONFIG` when required.

## Failure Simulations

| Command | What it does |
|---------|-------------|
| `make dev-simulate-failure` | Stop kubelet on a worker → node goes NotReady → NHC creates remediation CR |
| `make dev-simulate-network` | Block API server from a worker → tests SNR peer health decisions |
| `make dev-simulate-storm` | Stop kubelet on 2 workers → NHC detects storm, pauses remediation (requires 3 workers, the default) |
| `make dev-recover` | Restart kubelet, restore network, clean up CRs |

### Kind vs OpenShift recovery

On Kind, `dev-simulate-failure` stops kubelet via `docker exec`, which also kills the SNR agent pod on that node. Since a Kind container "reboot" doesn't restart kubelet, the automatic recovery can't complete — `dev-recover` simulates what a real reboot would do. The dev environment tests the detection/decision flow (NHC detects unhealthy node → creates SNR CR), not the full reboot cycle.

On OpenShift, SNR automatically reboots the unhealthy node, kubelet restarts on boot, and the node rejoins — full self-healing, no manual `dev-recover` needed.

**Kind** (detection flow only):
```bash
make dev-simulate-failure                # stop kubelet via docker exec
kubectl get selfnoderemediation -A -w    # watch SNR CR get created
make dev-recover                         # manually restart kubelet
```

**OpenShift** (full end-to-end):
```bash
make dev-simulate-failure                # prints oc debug command (safe by default)
# Or auto-execute:
DEV_FORCE_SIMULATE=true make dev-simulate-failure
kubectl get selfnoderemediation -A -w    # watch SNR CR + automatic reboot
# No dev-recover needed — SNR reboots the node automatically
```

## All Targets

| Target | Description |
|--------|-------------|
| `dev-setup` | Create Kind cluster with all dependencies (`SKIP_KIND=true` for external cluster, `KIND_HA=true` for 3 CP + 3 workers) |
| `dev-teardown` | Destroy Kind cluster and local registry (`KEEP_REGISTRY=true` preserves a shared registry) |
| `dev-kind-block-reclaim` | Record or reclaim a private PV with `NODE`, `ACTION=prepare\|reclaim`, `NAMESPACE`, and `POD`. |
| `dev-kind-block-fault` | Change one private mapping with `NODE` and `ACTION=error\|hang\|restore`. |
| `dev-build` | Build operator image and load into Kind (or push to ttl.sh) |
| `dev-deploy` | Build + install CRDs + deploy + configure cert-manager |
| `dev-redeploy` | Rebuild and restart (deletes pods to pick up new image) |
| `dev-undeploy` | Remove operator from cluster |
| `dev-bundle-run` | Deploy operator via OLM bundle (requires operator-sdk) |
| `dev-bundle-cleanup` | Remove OLM bundle deployment |
| `dev-olm-build-push` | Build and push source operator and bundle images |
| `dev-olm-catalog-build` | Build an FBC image for source upgrade testing |
| `dev-olm-catalog-push` | Build and push the source upgrade FBC image |
| `dev-olm-deploy` | Build and install the source bundle with OLM |
| `dev-olm-upgrade` | Build and upgrade an existing source bundle installation |
| `dev-olm-undeploy` | Remove an operator-sdk bundle installation |
| `dev-create-nhc` | Create NodeHealthCheck CR (auto-detects SNR/FAR/MDR remediator) |
| `dev-logs` | Tail operator controller-manager logs |
| `dev-describe` | Full summary (nodes, pods, CRs, leases, events) |
| `dev-summary` | Remediation flow timeline |
| `dev-events` | Show recent remediation-related events |
| `dev-wait` | Wait for all operator pods to be ready |
| `dev-shell` | Open a shell on a Kind node (`NODE=<name>`, default: first worker) |
| `dev-simulate-failure` | Stop kubelet on a worker |
| `dev-simulate-storm` | Stop kubelet on 2 workers |
| `dev-simulate-network` | Block API server from a worker |
| `dev-recover` | Recover all workers and clean up |
| `dev-help` | Show all dev targets |

## Using an Existing Cluster (OCP, etc.)

For external clusters (OCP, etc.), set `SKIP_KIND=true` to skip Kind
creation. Images are pushed to [ttl.sh](https://ttl.sh) — an anonymous,
ephemeral registry that requires no auth.

```bash
# Point kubectl at your cluster, then use the same workflow
export KUBECONFIG=~/.kube/my-ocp-cluster
export SKIP_KIND=true

make dev-setup              # Configures namespaces + cert-manager (no Kind)
make dev-deploy             # Builds image, pushes to ttl.sh, deploys
make dev-describe           # Verify everything is running
make dev-simulate-failure   # Prints oc debug command (safe by default)
make dev-undeploy           # Remove operator from cluster
```

Exporting `SKIP_KIND=true` ensures all targets know this is an external cluster.
Without it, auto-detection might find a local Kind cluster and use the wrong
image delivery method.

You can also use ttl.sh with a Kind cluster:

```bash
DEV_REGISTRY=ttl.sh make dev-deploy
```

**Note:** On external clusters, `dev-simulate-failure` prints the `oc debug` / SSH
commands to run instead of executing them directly (safety first). Set
`DEV_FORCE_SIMULATE=true` to auto-execute via `oc debug`.

## Configuration

| Variable | Default | Description |
|----------|---------|-------------|
| `KIND_HA` | `false` | Set to `true` for HA cluster (3 CP + 3 workers, for SNR CP testing) |
| `KIND_BLOCK_STORAGE` | `false` | Enable disposable Block devices for Kind. |
| `KIND_BLOCK_MODE` | `shared` | Select `shared` RWX, private `per-node` RWO, or private `per-node-rwx` CSI Block storage. |
| `KIND_BLOCK_MACHINE` | Selected automatically when unambiguous | Podman Machine for Block fixtures on macOS. The wrapper installs missing guest tools and provides a host kubeconfig. |
| `KIND_BLOCK_WORKERS` | `3` in private mode | Private worker count. The minimum is three for `per-node` and one for `per-node-rwx`. HA preserves the requested count. |
| `KIND_BLOCK_STATE_DIR` | `$XDG_STATE_HOME/medik8s/kind-block/<cluster>` | Absolute fixture directory. The default base is `$HOME/.local/state` when `XDG_STATE_HOME` is absent. Use the same directory for all fixture commands. |
| `SKIP_KIND` | `false` | Set to `true` to skip Kind creation (external cluster) |
| `DEV_REGISTRY` | `registry` (Kind) / `ttl.sh` (external) | Image delivery: `registry`, `local`, or `ttl.sh`. OLM bundles require a registry. |
| `DEV_IMG` | auto-generated | Override to use a custom image name |
| `TTL_SH_TTL` | `2h` | Image expiry when using ttl.sh |
| `MEDIK8S_CLUSTER_NAME` | `medik8s-dev` | Kind cluster name |
| `MEDIK8S_REGISTRY_NAME` | `kind-registry` | Local registry container name |
| `MEDIK8S_REGISTRY_PORT` | `5000` | Local registry host port |
| `KEEP_REGISTRY` | `false` | Preserve the registry container during `dev-teardown`, for example when another cluster shares it |
| `CONTAINER_TOOL` | auto-detected | `docker` or `podman` |
| `KUBECTL` | auto-detected | `kubectl` or `oc` |
| `NHC_UNHEALTHY_DURATION` | `300s` | Unhealthy condition duration for NHC CR |
| `DEV_FORCE_SIMULATE` | `false` | Set to `true` to auto-execute failure simulation on external clusters (via `oc debug`) |

## Operator Coverage

| Operator | Coverage | Notes |
|----------|----------|-------|
| NHC | Full | Node conditions, storm recovery, escalation, CP protection |
| NMO | Full | Cordon, drain, PDB-aware eviction. Pod restarts on startup (missing namespace `list` RBAC — NMO bug, stabilizes after ~4 restarts). |
| SNR | ~85% | Peer health, softdog watchdog, API check. No hardware watchdog. |
| FAR | Real fencing on Kind via `fence_kind` (`SETUP_DOCKER_SOCKET=true`) | `fence_kind` power-cycles worker Kind containers over the host Docker socket. Run with `SETUP_DOCKER_SOCKET=true make dev-setup`. `fence_kind` is present only in the e2e image, not the shipped operator image. |
| MDR | Direct MDR E2E with simulated Machine replacement | Use `SETUP_MDR_MOCK=true make dev-setup` with `MDR_CRD_DIR` set to the Machine API manifests to install the CRDs and prepare fixtures. From MDR, run `make dev-olm-deploy dev-wait`, supervise the one-shot watcher around `E2E_KIND=true make e2e-test`, then use `make dev-teardown`. The test target only runs Go tests; CI and the local runner own the watcher lifecycle. See [MDR simulation](kind-mdr.md). |
| SBR | Filesystem E2E and Block fixtures | Run Filesystem E2E with `SETUP_NFS_RWX=true SETUP_NULL_DEVICE_WATCHDOG=true make dev-setup`. The Block fixtures check storage setup only. Private mode does not qualify SBR remediation, boot evidence, or production CSI behavior. |

## Limitations

- **FAR fence agent execution** — `fence_kind` works on Kind (power-cycles worker containers); no IPMI/BMC or cloud APIs
- **MDR Machine API** — `SETUP_MDR_MOCK=true` installs Machine/MachineSet CRDs and worker fixtures; the MDR watcher simulates one replacement per fixture. Cloud provisioning, physical fencing, NHC integration, and the separate system-tests suite are not covered.
- **SBR shared storage** — no ODF
- **Hardware watchdog** — only softdog (software)
- **SNR `${IMG}` placeholders** — SNR manifests use `${IMG}` placeholders expanded by `envsubst`. The `dev-deploy` target handles this automatically, but running `kustomize build config/default | kubectl apply -f -` directly will produce `InvalidImageName` errors. The SNR controller reconciles DaemonSets from templates baked into the image, so image patches don't persist — always use `make dev-deploy` or `make dev-redeploy` for SNR.

For full-fidelity testing of these scenarios, use an OpenShift cluster with real hardware (BMC/IPMI for FAR, Machine API for MDR, ODF for SBR, hardware watchdog for SNR). The `SKIP_KIND=true` workflow supports deploying to external clusters.

---

# OLM Deployment (olm.mk)

The `olm.mk` file provides targets for deploying operators via OLM (Operator Lifecycle Manager) for testing production-like deployment paths locally.

## Quick Start

```bash
make deploy-olm          # Build, push to ttl.sh, install via OLM
make undeploy-olm        # Remove operator
make versions            # Show tool versions
```

## Setup

Add to the end of your operator's Makefile:

```makefile
# OLM deployment via shared olm.mk
OLM_OPERATOR_NAME ?= node-healthcheck-operator

# Shared OLM targets from medik8s/tools
TOOLS_DIR ?= $(shell cd .. && pwd)/tools
OLM_MK := $(TOOLS_DIR)/dev/olm.mk
ifeq ($(wildcard $(OLM_MK)),)
  TOOLS_DIR := $(shell pwd)/.tools
  OLM_MK := $(TOOLS_DIR)/dev/olm.mk
endif
-include $(OLM_MK)
ifeq ($(wildcard $(OLM_MK)),)
olm-% deploy-olm undeploy-olm versions:
	@echo "Downloading medik8s/tools into $(TOOLS_DIR)..."
	@if [ -d $(TOOLS_DIR) ]; then \
		if [ -f $(TOOLS_DIR)/.managed-by-makefile ]; then \
			echo "  Removing stale $(TOOLS_DIR)..."; rm -rf $(TOOLS_DIR); \
		else \
			echo "Error: $(TOOLS_DIR) exists but was not created by this Makefile."; \
			echo "       Remove it manually or set TOOLS_DIR to a valid medik8s/tools checkout."; exit 1; \
		fi; \
	fi
	@git clone --depth 1 https://github.com/medik8s/tools.git $(TOOLS_DIR)
	@touch $(TOOLS_DIR)/.managed-by-makefile
	@test -f $(OLM_MK) || { echo "Error: $(OLM_MK) not found after clone."; exit 1; }
	@$(MAKE) $@
endif
```

## Agent Images (SBR, etc.)

Operators with separate agent binaries (e.g., SBR's `sbr-agent`) should set `OLM_AGENT_IMAGES` before the include:

```makefile
OLM_OPERATOR_NAME ?= storage-based-remediation
OLM_AGENT_IMAGES ?= sbr-agent  # Space-separated for multiple agents
```

olm.mk automatically:
- Builds `cmd/<agent>/Dockerfile` → `ttl.sh/<operator>-<rev>-<agent>:1h`
- Generates `<agent>-role` RBAC via controller-gen
- Substitutes `${<AGENT_UPPER>_IMG}` placeholders in bundle manifests

## Available Targets

| Target | Description |
|--------|-------------|
| `deploy-olm` | Build, push to ttl.sh, and install via operator-sdk |
| `undeploy-olm` | Remove operator installed by deploy-olm |
| `versions` | Display tool and project versions |
| `olm-build-push` | Build and push images (without installing) |
| `olm-help` | Show OLM deployment help |

## Configuration Variables

| Variable | Default | Description |
|----------|---------|-------------|
| `OLM_OPERATOR_NAME` | *(required)* | Operator name |
| `OLM_OPERATOR_NAMESPACE` | `openshift-workload-availability` | Target namespace |
| `OLM_CHANNEL` | `stable` | OLM channel |
| `TTL_DURATION` | `1h` | Image expiry on ttl.sh |
| `OLM_AGENT_IMAGES` | *(empty)* | Space-separated agent names |

## Why OLM Deployment?

OLM deployment tests the production install path locally:
- Bundle manifest correctness
- RBAC via OLM (different from direct deployment)
- CatalogSource resolution
- Install/upgrade paths
- Operator registry integration

Complements `dev.mk` (fast dev loop) with production-path validation.
