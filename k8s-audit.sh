#!/usr/bin/env bash
# k8s-audit.sh - find risky workloads and permissions in a Kubernetes cluster.
#
#   ./k8s-audit.sh                    # all namespaces except the system ones
#   ./k8s-audit.sh -n shop            # one namespace
#   ./k8s-audit.sh --context staging --all
#
# Read-only, needs kubectl and jq. Uses your current kubectl context.
# Exit code: 0 no failures, 1 at least one FAIL, 2 cannot run.
set -uo pipefail

NAMESPACE='' ALL=0 KUBECTL=(kubectl)

usage() {
  cat <<'EOF'
Usage: k8s-audit.sh [options]

  -n, --namespace NAME   Only this namespace
  --context NAME         Use another kubectl context
  --all                  Include kube-system and similar namespaces
  -h, --help             Show this help
EOF
}

die() { printf '[ERROR] %s\n' "$*" >&2; exit 2; }

# Reads a pod list. Prints: STATUS <tab> namespace/pod[/container] <tab> message
pod_checks() {
  jq -r --argjson all "$ALL" '
    def bad($s; $t; $m): [$s, $t, $m] | @tsv;
    .items[]
    | select($all == 1 or (.metadata.namespace | test("^(kube-system|kube-public|kube-node-lease)$") | not))
    | select(.status.phase != "Succeeded")
    | . as $pod
    # Name the owner, so ten replicas of one Deployment are reported once.
    | (.metadata.ownerReferences[0]? // null) as $o
    | (if $o == null then .metadata.name
       elif $o.kind == "ReplicaSet" then ($o.name | sub("-[a-z0-9]+$"; ""))
       else $o.name end) as $name
    | "\(.metadata.namespace)/\($name)" as $p
    | (.spec.securityContext // {}) as $psc
    | (if .spec.hostNetwork then bad("FAIL"; $p; "Uses the network of the node") else empty end),
      (if .spec.hostPID then bad("FAIL"; $p; "Sees all processes of the node") else empty end),
      (if .spec.hostIPC then bad("FAIL"; $p; "Shares memory with the node") else empty end),
      (.spec.volumes[]? | select(.hostPath) | bad("FAIL"; $p; "Mounts \(.hostPath.path) from the node")),
      (if (.spec.serviceAccountName // "default") == "default" and .spec.automountServiceAccountToken != false
        then bad("WARN"; $p; "Gets an API token of the default service account") else empty end),
      ((.spec.containers + (.spec.initContainers // []))[]
        | (.securityContext // {}) as $sc
        | "\($p)/\(.name)" as $c
        | (if $sc.privileged then bad("FAIL"; $c; "Runs privileged, which equals root on the node") else empty end),
          (($sc.capabilities.add // [])[] | select(test("^(CAP_)?(ALL|SYS_ADMIN|SYS_PTRACE|SYS_MODULE|NET_ADMIN|SYS_RAWIO|DAC_READ_SEARCH)$"))
            | bad("FAIL"; $c; "Adds the capability \(.)")),
          (if (($sc.runAsNonRoot // $psc.runAsNonRoot) != true) and (($sc.runAsUser // $psc.runAsUser // 0) == 0)
            then bad("WARN"; $c; "May run as root (set runAsNonRoot: true)") else empty end),
          (if $sc.allowPrivilegeEscalation != false and ($sc.privileged | not)
            then bad("WARN"; $c; "May gain more rights (set allowPrivilegeEscalation: false)") else empty end),
          (if $sc.readOnlyRootFilesystem != true then bad("WARN"; $c; "Can change its own files (set readOnlyRootFilesystem: true)") else empty end),
          (if .resources.limits.memory == null then bad("WARN"; $c; "No memory limit") else empty end),
          (if (.image | (contains("@sha256:") | not) and ((split("/") | last | contains(":") | not) or endswith(":latest")))
            then bad("WARN"; $c; "Uses the latest tag: \(.image)") else empty end),
          (.env[]? | select(.value != null and .value != "" and (.name | test("(PASSWORD|PASSWD|SECRET|TOKEN|API_?KEY|PRIVATE_KEY)"; "i"))
              and (.name | test("_(FILE|PATH|NAME)$"; "i") | not))
            | bad("WARN"; $c; "Secret written in the manifest: \(.name) (use a Secret)"))
      )'
}

binding_checks() {
  jq -r '
    .items[]
    | select(.roleRef.name == "cluster-admin")
    | . as $b | .subjects[]?
    | select((.kind == "Group" and .name == "system:masters") | not)
    | select((.namespace // "") != "kube-system")
    | ["FAIL", "clusterrolebinding/\($b.metadata.name)", "Makes \(.kind) \(if .namespace then .namespace + "/" else "" end)\(.name) a cluster admin"] | @tsv'
}

service_checks() {
  jq -r --argjson all "$ALL" '
    .items[]
    | select($all == 1 or (.metadata.namespace | test("^kube-") | not))
    | select(.spec.type == "NodePort" or .spec.type == "LoadBalancer")
    | ["WARN", "\(.metadata.namespace)/\(.metadata.name)", "Service is reachable from outside (\(.spec.type), port \([.spec.ports[].port] | map(tostring) | join(", ")))"] | @tsv'
}

# Namespaces that run pods but have no NetworkPolicy.
policy_checks() {
  comm -23 \
    <(jq -r --argjson all "$ALL" '.items[].metadata.namespace | select($all == 1 or (test("^kube-") | not))' <<<"$1" | sort -u) \
    <(jq -r '.items[].metadata.namespace' <<<"$2" | sort -u) |
    while read -r ns; do printf 'WARN\t%s\tNo NetworkPolicy, so every pod can reach every other pod\n' "$ns"; done
}

main() {
  while [[ $# -gt 0 ]]; do
    case $1 in
      -n | --namespace) [[ $# -ge 2 ]] || die "$1 needs a name"; NAMESPACE=$2 ALL=1; shift ;;
      --context) [[ $# -ge 2 ]] || die "$1 needs a name"; KUBECTL+=(--context "$2"); shift ;;
      --all) ALL=1 ;;
      -h | --help) usage; exit 0 ;;
      *) die "Unknown option: $1 (try --help)" ;;
    esac
    shift
  done
  local t
  for t in kubectl jq; do command -v "$t" >/dev/null || die "$t is not installed."; done

  local scope=(--all-namespaces) pods services policies bindings results
  if [[ -n $NAMESPACE ]]; then scope=(-n "$NAMESPACE"); fi
  echo "Cluster: $("${KUBECTL[@]}" config current-context 2>/dev/null || echo unknown)"
  pods=$("${KUBECTL[@]}" get pods "${scope[@]}" -o json) || die "Cannot read pods. Check your cluster access."
  services=$("${KUBECTL[@]}" get services "${scope[@]}" -o json) || die "Cannot read services."
  policies=$("${KUBECTL[@]}" get networkpolicies "${scope[@]}" -o json) || die "Cannot read network policies."

  results=$(
    pod_checks <<<"$pods"
    service_checks <<<"$services"
    policy_checks "$pods" "$policies"
    if [[ -z $NAMESPACE ]]; then
      if bindings=$("${KUBECTL[@]}" get clusterrolebindings -o json 2>/dev/null); then
        binding_checks <<<"$bindings"
      else
        echo "You may not read cluster role bindings, so those were not checked." >&2
      fi
    fi
  )
  results=$(grep . <<<"$results" | sort -t$'\t' -k1,1 -k2,2 -u -k3,3)

  local fails warns
  fails=$(grep -c '^FAIL' <<<"$results")
  warns=$(grep -c '^WARN' <<<"$results")
  if [[ -n $results ]]; then
    echo
    awk -F'\t' '{ printf "%-5s %-44s %s\n", $1, $2, $3 }' <<<"$results"
  fi
  printf '\n%d pod(s) read: %d failed, %d warnings\n' "$(jq '.items | length' <<<"$pods")" "$fails" "$warns"
  [[ $fails == 0 ]]
}

main "$@"
