# OLMv0 role-aggregation impact audit

`dev/olm-aggregation-impact.sh` measures what the platform-side fix for
RHSB-2026-022 / CVE-2026-133354 — disabling OLMv0 role aggregation via
`OLMConfig.spec.features.roleAggregation.disable: true` — breaks (if anything)
for one operator's CRDs. It also produces the `enableAPIs` entries an admin
would need if something legitimate depends on the aggregation.

## Quick start

From any operator repo (SNR, FAR, MDR, SBR — the CRD groups are
auto-discovered from `./config/crd/bases`):

```sh
make dev-rbac-aggregation-impact
make dev-rbac-aggregation-impact RBAC_AGG_SETUP_EXT_REMEDIATION=true
```

Direct usage (no make):

```sh
dev/olm-aggregation-impact.sh --api-groups storage-based-remediation.medik8s.io
dev/olm-aggregation-impact.sh --api-groups machine-deletion-remediation.medik8s.io \
    --setup-ext-remediation
dev/olm-aggregation-impact.sh --help
```

## What it checks

1. **Baseline authorization matrix** — `oc auth can-i` as cluster-admin, a
   throwaway namespace-`edit` user, and any ServiceAccounts you name.
2. **Tenant-path closure** — every operator rule in the built-in `edit`
   ClusterRole must be attributable to OLM's generated aggregate roles
   (`olm.managed: "true"`). If some rule survives that attribution, disabling
   aggregation would NOT close the tenant path — a security finding.
3. **Impact list** — every subject bound to the built-in `edit`/`admin`
   roles (RoleBindings and ClusterRoleBindings cluster-wide): these are the
   actors that lose operator-CRD access when aggregation is disabled. This is
   the review step the RHSB bulletin tells admins to do by hand.
4. **The NHC path** — with `--setup-ext-remediation`, the script creates the
   NHC-documented aggregation (a ClusterRole with an `aggregationRule`
   selecting `rbac.ext-remediation/aggregate-to-ext-remediation`, bound to a
   test SA) and verifies it grants exactly what the remediator's labeled
   roles declare. This path is plain Kubernetes RBAC aggregation and is
   independent of OLM's role aggregation, so it survives the change.
5. **Verdict** — PASS (nothing legitimate breaks, no `enableAPIs` needed) or
   FAIL with the specific remediation.

## Modes

| Mode | When | What it does |
|---|---|---|
| `audit` (default) | Any cluster | Non-mutating: static analysis + live `can-i` checks. Creates only a throwaway probe namespace (removed at exit). |
| `olmconfig` | Clusters with the fixed OLM | Flips the real `OLMConfig` switch, re-measures, restores it (exit-trap protected). `--mode auto` picks this when available. |

## Options (script flags / make variables)

| Flag | Make variable | Default |
|---|---|---|
| `--api-groups g1,g2` | `RBAC_AGG_API_GROUPS` | auto-discovered from `./config/crd/bases` |
| `--as-sa sa1,sa2` | `RBAC_AGG_SA_ACTORS` | (none) |
| `--setup-ext-remediation` | `RBAC_AGG_SETUP_EXT_REMEDIATION=true` | off |
| `--mode auto\|audit\|olmconfig` | `RBAC_AGG_MODE` | `auto` |
| `--timeout SECONDS` | `RBAC_AGG_TIMEOUT` | 180 |
| `--dry-run` | — | off |

## Exit codes

- `0` — PASS: no legitimate actor is affected; the tenant path closes fully.
- `1` — FAIL: a must-keep actor would lose access, or a security-relevant
  residual was found. The report names the affected subjects and prints the
  `enableAPIs` snippet to use.

## Requirements

- `oc` or `kubectl` logged in as cluster-admin (the tool impersonates users
  via `oc auth can-i --as` and reads RBAC cluster-wide).
- `python3` for the RBAC analysis.
- The operator's CRDs must exist on the cluster (run from a cluster where the
  operator is, or at least its CRDs are, installed).

## Reading the results

- **`fold into edit/admin/view`** — the OLM-generated ClusterRoles that
  currently feed the operator's permissions into the built-in roles. When
  aggregation is disabled, OLM stops creating/labeling these.
- **Subjects list** — everything found is currently relying on aggregation.
  Platform SAs bound to built-in `admin` by OpenShift itself (e.g. the
  template-instance controllers) appear here; losing operator-CRD access is
  harmless for them, but grant direct RBAC to anything that legitimately
  needs it.
- **ext-remediation WARN** — the operator's own `ext-remediation` labeled
  ClusterRole is not on this cluster (operator not OLM-installed). The
  aggregation mechanism is still verified; install the operator to verify its
  specific rules.
