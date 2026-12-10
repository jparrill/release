#!/bin/bash
set -euo pipefail

export KUBECONFIG="${SHARED_DIR}/kubeconfig"
E2E_HOSTED_CLUSTER_NAME=$(<"${SHARED_DIR}/cluster-name")
E2E_EXPECTED_DETERMINISTIC_LB_IP=$(<"${SHARED_DIR}/agent_cilium_lb_ip")
: "${E2E_HOSTED_CLUSTER_NAME:?expected the Agent HostedCluster name}"
: "${E2E_EXPECTED_DETERMINISTIC_LB_IP:?expected the reserved Cilium IPv4}"
export E2E_HOSTED_CLUSTER_NAME E2E_EXPECTED_DETERMINISTIC_LB_IP
export E2E_HOSTED_CLUSTER_NAMESPACE=cilium-ipam-e2e

# The v2 guest client reads its kubeconfig from the HostedCluster Secret,
# so it needs the dev-scripts proxy independently of nested_kubeconfig.
# shellcheck disable=SC1091
source "${SHARED_DIR}/proxy-conf.sh"
set +x

# Check the guest over the runner's proxied path before invoking Ginkgo.
oc --kubeconfig="${SHARED_DIR}/nested_kubeconfig" --request-timeout=30s get --raw=/readyz
oc --kubeconfig="${SHARED_DIR}/nested_kubeconfig" wait clusterversion/version \
    --for=condition=Available=True --timeout=20m || {
    wait_status=$?
    # DEBUG-CNTRLPLANE-5199: Collect guest status before teardown for one rehearsal.
    guest_debug() {
        oc --kubeconfig="${SHARED_DIR}/nested_kubeconfig" --request-timeout=20s "$@"
    }

    printf '[DEBUG-CNTRLPLANE-5199] Guest readiness snapshot at %s\n' "$(date -u +%FT%TZ)"
    guest_debug get clusterversion/version -o json | jq -c '
        .status | {desired: .desired.version, history: (.history[0] | {version, state, startedTime}),
        conditions: [.conditions[]? | {type, status, reason, lastTransitionTime}]}
    ' || true
    guest_debug get clusteroperators -o json | jq -c '
        .items[] | {operator: .metadata.name,
        conditions: [.status.conditions[]? | {type, status, reason, lastTransitionTime,
            message: (if (.message // "" | test("token|secret|credential|password|https?://|@"; "i"))
                      then "[redacted]" else .message end)}]}
    ' || true
    guest_debug get nodes -o 'custom-columns=NAME:.metadata.name,READY:.status.conditions[?(@.type=="Ready")].status,NETWORK_UNAVAILABLE:.status.conditions[?(@.type=="NetworkUnavailable")].status' || true
    guest_debug get events -A --field-selector=type=Warning --sort-by=.lastTimestamp \
        -o 'custom-columns=TIME:.lastTimestamp,NS:.metadata.namespace,KIND:.involvedObject.kind,NAME:.involvedObject.name,REASON:.reason,COUNT:.count' |
        tail -n 40 || true
    exit "${wait_status}"
}

report="${ARTIFACT_DIR}/junit_agent-cilium-deterministic-lb.xml"
/hypershift/bin/test-e2e-v2 --ginkgo.label-filter=agent-cilium-deterministic-lb-ip \
    --ginkgo.fail-on-empty --ginkgo.v --ginkgo.timeout=20m --e2e.junit-report="${report}"

python3 - "${report}" <<'PY'
import sys
import xml.etree.ElementTree as ET

cases = ET.parse(sys.argv[1]).findall(".//testcase")
if len(cases) != 1 or "Agent Cilium deterministic LoadBalancer IP" not in cases[0].get("name", ""):
    sys.exit("Expected exactly one Agent Cilium LB IPAM spec in JUnit")
case = cases[0]
if case.get("status") == "failed" and case.get("lifecycle") == "informing" and case.find("failure") is not None:
    print("Agent Cilium LB IPAM Informing spec failed; see the JUnit report")
elif case.get("status") != "passed" or any(case.find(tag) is not None for tag in ("failure", "error", "skipped")):
    sys.exit("The Agent Cilium LB IPAM spec did not run to completion; see the JUnit report")
PY
