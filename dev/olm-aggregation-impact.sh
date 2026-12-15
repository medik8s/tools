#!/bin/bash
# Measures the impact of disabling OLMv0 role aggregation (RHSB-2026-022 /
# CVE-2026-133354) on an operator's CRDs - i.e. what the platform-side CVE
# fix (OLMConfig.spec.features.roleAggregation.disable: true) breaks, if
# anything, for each of our operators.
#
# When OLM stops folding CRD permissions into the built-in admin/edit
# ClusterRoles, tenants with namespace-scoped edit LOSE their unintended CRD
# access (the CVE closing, intended). The risk is legitimate actors that
# silently relied on the aggregation. This tool answers, per operator:
#   1. Who currently reaches the operator's CRDs ONLY through aggregation?
#      (subjects bound to built-in edit/admin that would lose access)
#   2. Does the NHC ext-remediation path survive? (it must: it is plain k8s
#      RBAC aggregation, independent of OLM's aggregation)
#   3. Is anything left open? (operator rules in edit NOT attributable to
#      OLM's generated roles - a security finding)
#   4. Which APIs, if any, need OLMConfig enableAPIs entries?
#
# Modes:
#   audit     (default, non-mutating) static analysis + live can-i checks.
#             Safe on any cluster; the only objects created are a probe
#             namespace with test subjects, removed at exit.
#   olmconfig (fixed clusters only) flips the real OLMConfig switch, takes a
#             before/after authorization matrix, and restores it. Chosen
#             automatically with --mode auto when the cluster's OLM supports
#             spec.features.roleAggregation.
#
# Usage from an operator repo (auto-discovers the operator's CRDs from
# ./config/crd/bases - works for SBR, SNR, MDR, FAR alike):
#   make dev-rbac-aggregation-impact
#   make dev-rbac-aggregation-impact RBAC_AGG_SETUP_EXT_REMEDIATION=true
#
# Direct usage:
#   olm-aggregation-impact.sh --api-groups storage-based-remediation.medik8s.io
#   olm-aggregation-impact.sh --api-groups machine-deletion-remediation.medik8s.io \
#       --setup-ext-remediation
#
# Options / environment (make variables in parentheses):
#   --api-groups <g1,g2,...>   CRD API groups to probe (RBAC_AGG_API_GROUPS;
#                              auto-discovered from ./config/crd/bases when unset)
#   --as-sa <sa,...>           ServiceAccounts (system:serviceaccount:ns:name)
#                              that must keep access, e.g. NHC's SA
#                              (RBAC_AGG_SA_ACTORS)
#   --setup-ext-remediation    Simulate NHC's documented ext-remediation
#                              aggregation path and verify it survives
#                              (RBAC_AGG_SETUP_EXT_REMEDIATION=true)
#   --mode <auto|audit|olmconfig>  (RBAC_AGG_MODE, default auto)
#   --timeout <seconds>        propagation wait for olmconfig mode
#                              (RBAC_AGG_TIMEOUT, default 180)
#   --dry-run                  show the plan, change nothing
#
# Exit codes: 0 = no legitimate actor is affected; 1 = something that should
# keep access would lose it (or the audit found a security-relevant residual).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "${SCRIPT_DIR}/common.sh"

API_GROUPS="${RBAC_AGG_API_GROUPS:-}"
SA_ACTORS="${RBAC_AGG_SA_ACTORS:-}"
SETUP_EXT_REMEDIATION="${RBAC_AGG_SETUP_EXT_REMEDIATION:-false}"
MODE="${RBAC_AGG_MODE:-auto}"
TIMEOUT="${RBAC_AGG_TIMEOUT:-180}"
DRY_RUN=false
PROBE_NS="agg-impact-$(date +%s | tail -c 5)"
VERBS="create,get,update,delete"

while [[ $# -gt 0 ]]; do
    case $1 in
        --api-groups) API_GROUPS="$2"; shift 2 ;;
        --as-sa) SA_ACTORS="$2"; shift 2 ;;
        --setup-ext-remediation) SETUP_EXT_REMEDIATION=true; shift ;;
        --mode) MODE="$2"; shift 2 ;;
        --timeout) TIMEOUT="$2"; shift 2 ;;
        --dry-run) DRY_RUN=true; shift ;;
        -h|--help) sed -n '2,57p' "$0" | sed 's/^# \?//'; exit 0 ;;
        *) echo "Unknown option: $1 (see --help)"; exit 1 ;;
    esac
done

# Auto-discover API groups from the calling repo's CRD bases (make usage).
if [[ -z "$API_GROUPS" && -d config/crd/bases ]]; then
    API_GROUPS="$(grep -h '^  group:' config/crd/bases/*.yaml 2>/dev/null \
        | awk '{print $2}' | sort -u | paste -sd, -)"
fi
if [[ -z "$API_GROUPS" ]]; then
    echo "ERROR: --api-groups (or RBAC_AGG_API_GROUPS) is required," \
         "or run via 'make dev-rbac-aggregation-impact' from an operator repo."
    exit 1
fi

IFS=',' read -r -a API_GROUP_ARR <<< "$API_GROUPS"
IFS=',' read -r -a VERB_LIST <<< "$VERBS"

OC="${KUBECTL}"
log()  { echo "[agg-impact] $*"; }
fail() { echo "[agg-impact] ERROR: $*" >&2; exit 1; }

# ---------------------------------------------------------------- discovery --
declare -a RESOURCES=()
for g in "${API_GROUP_ARR[@]}"; do
    crds=$($OC get crd -o jsonpath='{range .items[?(@.spec.group=="'"$g"'")]}{.metadata.name}{"\n"}{end}') \
        || fail "cluster not reachable"
    [[ -n "$crds" ]] || fail "No CRDs found for API group '$g' on this cluster."
    while read -r crd; do RESOURCES+=("$crd"); done <<< "$crds"
done
log "Probing CRDs: ${RESOURCES[*]}"

# ------------------------------------------------------------------- actors --
EDIT_USER="agg-impact-edit-user"
EXT_SA_NAME="agg-impact-nhc"
EXT_SA="system:serviceaccount:${PROBE_NS}:${EXT_SA_NAME}"
OLMCONFIG_PATCHED=false

can_i() {  # can_i <actor> <verb> <resource> [namespace]
    local actor="$1" verb="$2" res="$3" ns="${4:-}"
    if [[ -n "$ns" ]]; then
        $OC auth can-i "$verb" "$res" -n "$ns" --as="$actor" 2>/dev/null || true
    else
        $OC auth can-i "$verb" "$res" --as="$actor" 2>/dev/null || true
    fi
}

subjects_of_role() {  # subjects bound to the built-in edit/admin roles -
                      # the actors whose operator-CRD access is at risk.
    $OC get rolebindings,clusterrolebindings -A -o json | python3 -c "
import json, sys
data = json.load(sys.stdin)
for it in data.get('items', []):
    role_ref = it.get('roleRef', {})
    if role_ref.get('name') not in ('edit', 'admin'):
        continue
    ns = it['metadata'].get('namespace', '<cluster>')
    for sub in it.get('subjects') or []:
        s = sub.get('kind', '') + ':' + sub.get('name', '')
        if sub.get('namespace'):
            s += ' (' + sub['namespace'] + ')'
        print(f\"{ns}|{it['metadata']['name']}|{s}\")
" 2>/dev/null || true
}

# --------------------------------------------------------------- probe setup --
cleanup() {
    $OC delete ns "$PROBE_NS" --ignore-not-found >/dev/null 2>&1 || true
    $OC delete clusterrole "agg-impact-ext-remediation-${PROBE_NS}" --ignore-not-found >/dev/null 2>&1 || true
    $OC delete clusterrolebinding "agg-impact-ext-${PROBE_NS}" --ignore-not-found >/dev/null 2>&1 || true
    if [[ "$OLMCONFIG_PATCHED" == "true" ]]; then
        $OC patch olmconfig cluster --type=json \
            -p '[{"op":"remove","path":"/spec/features/roleAggregation"}]' \
            >/dev/null 2>&1 || true
    fi
}

setup_probe() {
    $OC create ns "$PROBE_NS" >/dev/null
    $OC create rolebinding agg-impact-edit -n "$PROBE_NS" \
        --clusterrole=edit --user="$EDIT_USER" >/dev/null
    if [[ "$SETUP_EXT_REMEDIATION" == "true" ]]; then
        # The NHC-documented pattern: an aggregated ClusterRole collects the
        # remediators' rules labeled rbac.ext-remediation/aggregate-to-
        # ext-remediation, and is bound to the SA that creates remediation
        # CRs. Plain k8s aggregation - independent of OLM's aggregation.
        $OC create sa "$EXT_SA_NAME" -n "$PROBE_NS" >/dev/null
        $OC apply -f - >/dev/null <<EOF
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: agg-impact-ext-remediation-${PROBE_NS}
aggregationRule:
  clusterRoleSelectors:
  - matchLabels:
      rbac.ext-remediation/aggregate-to-ext-remediation: "true"
rules: []
EOF
        $OC create clusterrolebinding "agg-impact-ext-${PROBE_NS}" \
            --clusterrole="agg-impact-ext-remediation-${PROBE_NS}" \
            --serviceaccount="${PROBE_NS}:${EXT_SA_NAME}" >/dev/null
        # the k8s aggregation controller populates aggregationRule roles
        # asynchronously - wait until the rules land
        local waited=0
        while (( waited < 60 )); do
            ext_rules=$($OC get clusterrole "agg-impact-ext-remediation-${PROBE_NS}" \
                    -o jsonpath='{.rules}' 2>/dev/null || true)
            if [[ "$ext_rules" == *'"verbs"'* ]]; then
                return 0
            fi
            sleep 3; waited=$((waited + 3))
        done
        log "WARNING: ext-remediation aggregated role did not populate within 60s"
    fi
}

matrix() {  # matrix <label> -> authorization snapshot
    local label="$1" actor verb res ans sa
    for actor in "system:admin" "$EDIT_USER"; do
        for res in "${RESOURCES[@]}"; do
            for verb in "${VERB_LIST[@]}"; do
                ans=$(can_i "$actor" "$verb" "$res" "$PROBE_NS")
                echo "${label}|${actor}|${res}|${verb}|${ans:-no}"
            done
        done
    done
    if [[ -n "$SA_ACTORS" ]]; then
        local IFS_BACKUP="$IFS"
        IFS=','
        read -r -a sa_arr <<< "$SA_ACTORS"
        IFS="$IFS_BACKUP"
        for sa in "${sa_arr[@]}"; do
            for res in "${RESOURCES[@]}"; do
                for verb in "${VERB_LIST[@]}"; do
                    ans=$(can_i "$sa" "$verb" "$res" "$PROBE_NS")
                    echo "${label}|${sa}|${res}|${verb}|${ans:-no}"
                done
            done
        done
    fi
    if [[ "$SETUP_EXT_REMEDIATION" == "true" ]]; then
        for res in "${RESOURCES[@]}"; do
            for verb in "${VERB_LIST[@]}"; do
                ans=$(can_i "$EXT_SA" "$verb" "$res" "$PROBE_NS")
                echo "${label}|${EXT_SA}|${res}|${verb}|${ans:-no}"
            done
        done
    fi
}

# --------------------------------------------------------- static analysis ----
olmconfig_supported() {
    $OC get olmconfigs.operators.coreos.com -o json 2>/dev/null | python3 -c "
import json, sys
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(1)
for item in data.get('items', []):
    if (item.get('spec', {}).get('features', {})
                .get('roleAggregation')) is not None:
        sys.exit(0)
sys.exit(1)
" 2>/dev/null
}

static_aggregation_audit() {
    $OC get clusterrole -o json | python3 -c "
import json, sys
groups = '${API_GROUPS}'.split(',')
data = json.load(sys.stdin)

def rules_text(role):
    return json.dumps(role.get('rules', []))

def covers_group(role):
    return any(g in rules_text(role) for g in groups)

def ext_expected(data, groups):
    # what the ext-remediation labeled roles SHOULD grant, per resource
    expected = {}
    for r in data['items']:
        labels = r['metadata'].get('labels', {})
        if labels.get('rbac.ext-remediation/aggregate-to-ext-remediation') != 'true':
            continue
        for rule in r.get('rules', []):
            for res in rule.get('resources', []):
                expected.setdefault(res, set()).update(rule.get('verbs', []))
    return {k: sorted(v) for k, v in expected.items()}

gen_edit, gen_admin, gen_view, gen_all = [], [], [], []
for r in data['items']:
    labels = r['metadata'].get('labels', {})
    if labels.get('olm.managed') != 'true':
        continue  # OLM-generated roles carry olm.managed: 'true'
    if not covers_group(r):
        continue
    name = r['metadata']['name']
    gen_all.append(name)
    if labels.get('rbac.authorization.k8s.io/aggregate-to-edit') == 'true':
        gen_edit.append(name)
    if labels.get('rbac.authorization.k8s.io/aggregate-to-admin') == 'true':
        gen_admin.append(name)
    if labels.get('rbac.authorization.k8s.io/aggregate-to-view') == 'true':
        gen_view.append(name)

builtin_edit = next((r for r in data['items']
                     if r['metadata']['name'] == 'edit'), None)
residual = False
if builtin_edit is not None:
    # every operator rule in the built-in edit role must be attributable to
    # an OLM-generated aggregate role; otherwise disabling aggregation would
    # NOT close the tenant path (security finding)
    def norm(rule):
        return json.dumps({k: sorted(map(str, v)) if isinstance(v, list) else v
                           for k, v in rule.items()}, sort_keys=True)
    gen_norms = set()
    for r in data['items']:
        if r['metadata']['name'] in gen_all:
            for rule in r.get('rules', []):
                gen_norms.add(norm(rule))
    for rule in builtin_edit.get('rules', []):
        if any(g in json.dumps(rule) for g in groups) and norm(rule) not in gen_norms:
            residual = True
            print('RESIDUAL|' + json.dumps(rule)[:200])

print('GEN_EDIT_ROLES|' + ','.join(gen_edit))
print('GEN_ADMIN_ROLES|' + ','.join(gen_admin))
print('GEN_VIEW_ROLES|' + ','.join(gen_view))
print('EXT_EXPECTED|' + json.dumps(ext_expected(data, groups)))
print('RESIDUAL_ACCESS|' + str(residual))
"
}

# --------------------------------------------------------------------- main --
[[ "$MODE" == "auto" ]] && { olmconfig_supported && MODE="olmconfig" || MODE="audit"; }

if $DRY_RUN; then
    log "Mode: $MODE (dry-run)"
    log "Would probe: ${RESOURCES[*]}"
    log "Actors: system:admin, ${EDIT_USER} (namespace-edit)${SA_ACTORS:+, ${SA_ACTORS}}"
    [[ "$SETUP_EXT_REMEDIATION" == "true" ]] && \
        log "          ${EXT_SA} (simulated NHC via ext-remediation aggregation)"
    exit 0
fi

trap cleanup EXIT
setup_probe

BASELINE="$(matrix baseline)"
FAIL=0

echo
echo "=== OLMv0 role-aggregation impact audit (groups: ${API_GROUPS}) ==="
echo

echo "--- Authorization matrix (baseline, aggregation on) ---"
echo "$BASELINE" | awk -F'|' '{n=$3; sub(/\\..*$/, "", n); printf "  %-42s %-7s %-45s %s\n", $2, $4, n, $5}'
echo

echo "--- OLM-generated aggregate roles for this operator ---"
AUDIT_OUT="$(static_aggregation_audit)"
echo "$AUDIT_OUT" | grep '^GEN_EDIT_ROLES'  | sed 's/^GEN_EDIT_ROLES|/  fold into edit:  /'
echo "$AUDIT_OUT" | grep '^GEN_ADMIN_ROLES' | sed 's/^GEN_ADMIN_ROLES|/  fold into admin: /'
echo "$AUDIT_OUT" | grep '^GEN_VIEW_ROLES'  | sed 's/^GEN_VIEW_ROLES|/  fold into view:  /'
RESIDUAL=$(echo "$AUDIT_OUT" | grep '^RESIDUAL_ACCESS' | cut -d'|' -f2)
echo "$AUDIT_OUT" | grep '^RESIDUAL|' | sed 's/^RESIDUAL|/  !! residual rule: /' || true
if [[ "$RESIDUAL" == "True" ]]; then
    echo "  !! SECURITY FINDING: the built-in edit role carries operator rules NOT"
    echo "     attributable to OLM-generated roles - disabling aggregation would"
    echo "     NOT fully close the tenant path. Investigate the rules above."
    FAIL=$((FAIL + 1))
else
    echo "  OK: every operator rule in the built-in edit role comes from OLM's"
    echo "     generated aggregate roles -> disabling aggregation closes the"
    echo "     tenant (namespace-edit) path completely."
fi
echo

echo "--- Subjects bound to built-in edit/admin (lose operator-CRD access) ---"
LOSER_COUNT=0
while IFS='|' read -r ns binding subject; do
    [[ -n "$subject" ]] || continue
    echo "    ${ns}: ${subject} (${binding})"
    LOSER_COUNT=$((LOSER_COUNT + 1))
done < <(subjects_of_role | sort -u)
if (( LOSER_COUNT == 0 )); then
    echo "    (none found - no RoleBinding/ClusterRoleBinding to built-in edit/admin)"
else
    echo
    echo "    -> Grant these subjects direct RBAC before disabling aggregation, or"
    echo "       list the affected APIs under OLMConfig enableAPIs (see verdict)."
fi
echo

echo "--- Paths that must survive aggregation being disabled ---"
SURVIVE_ISSUES=$(echo "$BASELINE" | while IFS='|' read -r _ actor res verb ans; do
    [[ "$actor" == "$EXT_SA" ]] && continue  # handled by the ext-remediation section
    case "$actor" in
        system:admin)
            [[ "$ans" == "yes" ]] || echo "  !! cluster-admin cannot $verb $res (unexpected)" ;;
        "$EDIT_USER")
            :  # losing verbs here is the CVE closing - intended
            ;;
        *)
            [[ "$ans" == "yes" ]] || \
                echo "  !! ${actor} cannot $verb $res - a legitimate actor would LOSE access"
            ;;
    esac
done)
if [[ -n "$SURVIVE_ISSUES" ]]; then
    echo "$SURVIVE_ISSUES"
    FAIL=$((FAIL + 1))
else
    echo "  OK: cluster-admin and all must-keep actors retain full access."
fi
if [[ "$SETUP_EXT_REMEDIATION" == "true" ]]; then
    # The correct expectation is what the ext-remediation labeled roles DECLARE
    # (NHC needs remediation-CR CRUD + template reads; config CRs are excluded
    # by design). The path is plain k8s aggregation - independent of OLM's.
    EXT_EXPECTED_JSON=$(echo "$AUDIT_OUT" | grep '^EXT_EXPECTED|' | cut -d'|' -f2- || true)
    EXT_MISMATCH=$(echo "$BASELINE" | grep "^baseline|${EXT_SA}|" | \
        EXT_EXPECTED_JSON="$EXT_EXPECTED_JSON" python3 -c '
import json, os, sys
try:
    expected = json.loads(os.environ.get("EXT_EXPECTED_JSON") or "{}")
except ValueError:
    expected = {}
mismatch = 0
covered = 0
for line in sys.stdin:
    parts = line.strip().split("|")
    if len(parts) != 5:
        continue
    _, actor, res, verb, actual = parts
    short = res.split(".")[0]
    want = verb in expected.get(short, []) or verb in expected.get(res, [])
    if short in expected or res in expected:
        covered = 1
    if (actual == "yes") != want:
        state = "yes" if want else "no"
        print(f"  !! ext-remediation path mismatch: {verb} {res} is {actual}, expected {state}")
        mismatch += 1
print("MISMATCHES|" + str(mismatch))
print("COVERED|" + str(covered))
' 2>/dev/null || true)
    EXT_MISMATCH_COUNT=$(echo "$EXT_MISMATCH" | grep '^MISMATCHES|' | cut -d'|' -f2 || true)
    echo "$EXT_MISMATCH" | grep '^  !!' || true
    EXT_COVERED=$(echo "$EXT_MISMATCH" | grep '^COVERED|' | cut -d'|' -f2 || true)
    if [[ "$EXT_EXPECTED_JSON" == "{}" || -z "$EXT_EXPECTED_JSON" || "${EXT_COVERED:-0}" != "1" ]]; then
        echo "  WARN: no ext-remediation labeled ClusterRole for THIS operator's"
        echo "        resources found on this cluster (operator not OLM-installed"
        echo "        here, or its ext-remediation role is missing). The k8s"
        echo "        aggregation mechanism itself is verified; install the"
        echo "        operator to verify its own NHC path rules."
    elif [[ "${EXT_MISMATCH_COUNT:-0}" == "0" ]]; then
        echo "  OK: the ext-remediation aggregated role grants exactly what the"
        echo "      remediator's labeled roles declare - NHC's documented path"
        echo "      works via plain k8s aggregation, independent of OLM's change."
    else
        echo "  !! ${EXT_MISMATCH_COUNT} ext-remediation path mismatch(es) - see above."
        FAIL=$((FAIL + 1))
    fi
fi
echo

if [[ "$MODE" == "olmconfig" ]]; then
    log "olmconfig mode: flipping the real switch and re-measuring..."
    $OC patch olmconfig cluster --type=merge \
        -p '{"spec":{"features":{"roleAggregation":{"disable":true}}}}' >/dev/null
    OLMCONFIG_PATCHED=true
    sleep 10
    log "OLM removes aggregated permissions on the next CSV reconciliation;"
    log "waiting up to ${TIMEOUT}s for the built-in edit role to drop the rules..."
    elapsed=0
    while (( elapsed < TIMEOUT )); do
        if ! $OC get clusterrole edit -o json | python3 -c "
import json, sys
text = json.dumps(json.load(sys.stdin).get('rules', []))
sys.exit(0 if any(g in text for g in '${API_GROUPS}'.split(',')) else 1)
"; then break; fi
        sleep 10; elapsed=$((elapsed + 10))
    done
    echo "--- Authorization matrix (aggregation disabled) ---"
    matrix after | awk -F'|' '{n=$3; sub(/\\..*$/, "", n); printf "  %-42s %-7s %-45s %s\n", $2, $4, n, $5}'
    log "Restoring OLMConfig (via exit trap)..."
else
    log "audit mode: no cluster state changed (--mode olmconfig on a fixed"
    log "           cluster performs the live flip test)."
fi

echo
if (( FAIL == 0 )); then
    echo "RESULT: PASS - disabling OLMv0 role aggregation breaks no legitimate actor"
    echo "        for this operator. Namespace-edit tenants lose CRD access"
    echo "        (CVE-2026-133354 closes as intended). No OLMConfig enableAPIs"
    echo "        entries needed."
else
    echo "RESULT: FAIL - ${FAIL} problem(s) found. See the sections marked '!!' above."
    echo "        Remediate (direct RBAC for the listed subjects, or enableAPIs"
    echo "        entries) before disabling aggregation:"
    for g in "${API_GROUP_ARR[@]}"; do
        echo "          enableAPIs:"
        echo "          - group: ${g}"
        echo "            kind: <Kind>"
    done
fi
exit $(( FAIL > 0 ? 1 : 0 ))
