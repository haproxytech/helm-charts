#!/bin/bash
#
# Local Helm chart testing script.
# Runs lint and template rendering for each ci/ values file.
#
# Usage:
#   ./test/local-test.sh                           # test all charts
#   ./test/local-test.sh haproxy-unified-gateway   # test only HUG
#   ./test/local-test.sh kubernetes-ingress        # test only ingress
#

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PASSED=0
FAILED=0
SKIPPED=0
FAILURES=()

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
BOLD='\033[1m'
NC='\033[0m'

log_pass() { echo -e "  ${GREEN}PASS${NC} $1"; PASSED=$((PASSED + 1)); }
log_fail() { echo -e "  ${RED}FAIL${NC} $1"; FAILED=$((FAILED + 1)); FAILURES+=("$1"); }
log_skip() { echo -e "  ${YELLOW}SKIP${NC} $1"; SKIPPED=$((SKIPPED + 1)); }
log_section() { echo -e "\n${BOLD}=== $1 ===${NC}"; }

# Determine which charts to test
find_charts() {
    local filter="${1:-}"
    local charts=()

    for dir in "$REPO_ROOT"/*/; do
        [ -f "$dir/Chart.yaml" ] || continue
        local name
        name="$(basename "$dir")"
        if [ -n "$filter" ] && [ "$name" != "$filter" ]; then
            continue
        fi
        charts+=("$name")
    done

    if [ ${#charts[@]} -eq 0 ]; then
        echo "No charts found${filter:+ matching '$filter'}." >&2
        exit 1
    fi

    echo "${charts[@]}"
}

# 1. helm lint with default values
test_lint() {
    local chart="$1"
    local label="$chart: helm lint (defaults)"

    if helm lint "$REPO_ROOT/$chart" --quiet 2>/dev/null; then
        log_pass "$label"
    else
        log_fail "$label"
    fi
}

# 2. helm template with default values
test_template_defaults() {
    local chart="$1"
    local label="$chart: helm template (defaults)"

    if helm template test-release "$REPO_ROOT/$chart" >/dev/null 2>&1; then
        log_pass "$label"
    else
        log_fail "$label"
    fi
}

# 3. helm lint + template for each ci/ values file
test_ci_values() {
    local chart="$1"
    local ci_dir="$REPO_ROOT/$chart/ci"

    if [ ! -d "$ci_dir" ]; then
        log_skip "$chart: no ci/ directory"
        return
    fi

    local count=0
    for values_file in "$ci_dir"/*.yaml "$ci_dir"/*.yml; do
        [ -f "$values_file" ] || continue
        count=$((count + 1))

        local fname
        fname="$(basename "$values_file")"

        # lint
        local lint_label="$chart: lint ci/$fname"
        if helm lint "$REPO_ROOT/$chart" -f "$values_file" --quiet 2>/dev/null; then
            log_pass "$lint_label"
        else
            log_fail "$lint_label"
        fi

        # template
        local tmpl_label="$chart: template ci/$fname"
        local output
        if output=$(helm template test-release "$REPO_ROOT/$chart" -f "$values_file" 2>&1); then
            log_pass "$tmpl_label"
        else
            log_fail "$tmpl_label"
            echo "$output" | head -5 | sed 's/^/    /'
        fi
    done

    if [ "$count" -eq 0 ]; then
        log_skip "$chart: ci/ directory is empty"
    fi
}

# 4. Check Chart.yaml required fields
test_chart_metadata() {
    local chart="$1"
    local chart_yaml="$REPO_ROOT/$chart/Chart.yaml"
    local label="$chart: Chart.yaml metadata"

    local ok=true
    for field in name version appVersion description; do
        if ! grep -q "^${field}:" "$chart_yaml"; then
            echo -e "  ${RED}FAIL${NC} $chart: Chart.yaml missing '$field'"
            FAILED=$((FAILED + 1))
            FAILURES+=("$chart: Chart.yaml missing '$field'")
            ok=false
        fi
    done

    # Artifact Hub parses each artifacthub.io/changes entry as YAML. An unquoted
    # entry containing ": " or " #" becomes a map or gets truncated, and the
    # whole package is rejected ("invalid changes annotation").
    local bad
    bad=$(awk '
        /^  artifacthub.io\/changes:/ { f = 1; next }
        f && /^  [^ ]/ { f = 0 }
        f && /^    - [^"'\''{]/ && !/^    - kind: / && /(: | #|:$)/
    ' "$chart_yaml")
    if [ -n "$bad" ]; then
        echo -e "  ${RED}FAIL${NC} $chart: unquoted artifacthub.io/changes entry:"
        sed 's/^/    /' <<< "$bad"
        FAILED=$((FAILED + 1))
        FAILURES+=("$chart: unquoted artifacthub.io/changes entry")
        ok=false
    fi

    if $ok; then
        log_pass "$label"
    fi
}

# 5. Verify template renders different output for Deployment vs DaemonSet (if applicable)
test_kind_switch() {
    local chart="$1"
    local values_yaml="$REPO_ROOT/$chart/values.yaml"

    # Only test if chart has both Deployment and DaemonSet templates
    if ! grep -q 'kind: Deployment' "$values_yaml" 2>/dev/null; then
        return
    fi
    if [ ! -f "$REPO_ROOT/$chart/templates/controller-daemonset.yaml" ]; then
        return
    fi

    local label="$chart: Deployment vs DaemonSet renders differently"

    local deploy_out daemon_out
    deploy_out=$(helm template test-release "$REPO_ROOT/$chart" --set controller.kind=Deployment 2>&1)
    daemon_out=$(helm template test-release "$REPO_ROOT/$chart" --set controller.kind=DaemonSet 2>&1)

    if [ $? -ne 0 ]; then
        log_fail "$label (DaemonSet template failed)"
        return
    fi

    if echo "$deploy_out" | grep -q 'kind: Deployment' && echo "$daemon_out" | grep -q 'kind: DaemonSet'; then
        log_pass "$label"
    else
        log_fail "$label"
    fi
}

# 6. Verify HugConf cleanup hook renders correctly
test_hugconf_cleanup() {
    local chart="$1"
    local values_yaml="$REPO_ROOT/$chart/values.yaml"

    if ! grep -q 'hugconf:' "$values_yaml" 2>/dev/null; then
        return
    fi

    # Cleanup resources should render when hugconf.create=true (default)
    local label="$chart: HugConf cleanup hook renders when hugconf.create=true"
    local output
    output=$(helm template test-release "$REPO_ROOT/$chart" \
        --set hugconf.create=true 2>&1)
    if echo "$output" | grep -q 'hugconf-cleanup' && echo "$output" | grep -q '"helm.sh/hook": pre-delete'; then
        log_pass "$label"
    else
        log_fail "$label"
    fi

    # Cleanup resources should NOT render when hugconf.create=false
    label="$chart: HugConf cleanup hook skipped when hugconf.create=false"
    output=$(helm template test-release "$REPO_ROOT/$chart" \
        --set hugconf.create=false 2>&1)
    if echo "$output" | grep -q 'hugconf-cleanup'; then
        log_fail "$label"
    else
        log_pass "$label"
    fi

    # Verify the cleanup Job uses the correct HugConf name
    label="$chart: HugConf cleanup Job targets correct resource name"
    output=$(helm template test-release "$REPO_ROOT/$chart" \
        --set hugconf.create=true \
        --set hugconf.name=my-custom-hugconf 2>&1)
    if echo "$output" | grep -q 'hugconfs/my-custom-hugconf'; then
        log_pass "$label"
    else
        log_fail "$label"
    fi

    # Cleanup Job resources should be omitted by default and rendered when set
    label="$chart: HugConf cleanup Job omits resources by default"
    output=$(helm template test-release "$REPO_ROOT/$chart" -s templates/controller-hugconf-cleanup.yaml 2>&1)
    if echo "$output" | grep -qE 'requests:|limits:'; then
        log_fail "$label"
    else
        log_pass "$label"
    fi

    label="$chart: HugConf cleanup Job renders resources when set"
    output=$(helm template test-release "$REPO_ROOT/$chart" -s templates/controller-hugconf-cleanup.yaml \
        --set hugconf.cleanup.resources.requests.cpu=10m \
        --set hugconf.cleanup.resources.limits.memory=32Mi 2>&1)
    if echo "$output" | grep -q 'cpu: 10m' && echo "$output" | grep -q 'memory: 32Mi'; then
        log_pass "$label"
    else
        log_fail "$label"
    fi

    # frontendPolicyRef should be omitted by default and rendered when set
    label="$chart: HugConf omits frontendPolicyRef by default"
    output=$(helm template test-release "$REPO_ROOT/$chart" -s templates/controller-hugconf.yaml 2>&1)
    if echo "$output" | grep -q 'frontendPolicyRef:'; then
        log_fail "$label"
    else
        log_pass "$label"
    fi

    label="$chart: HugConf renders frontendPolicyRef when set"
    output=$(helm template test-release "$REPO_ROOT/$chart" -s templates/controller-hugconf.yaml \
        --set hugconf.frontendPolicyRef.name=tuning \
        --set hugconf.frontendPolicyRef.namespace=platform 2>&1)
    if echo "$output" | grep -q 'frontendPolicyRef:' && \
       echo "$output" | grep -q 'name: tuning' && \
       echo "$output" | grep -q 'namespace: platform'; then
        log_pass "$label"
    else
        log_fail "$label"
    fi
}

# 7. Verify controller metrics port and metricsAuth flag render correctly
test_metrics_port() {
    local chart="$1"
    local values_yaml="$REPO_ROOT/$chart/values.yaml"

    if ! grep -q 'metricsAuth:' "$values_yaml" 2>/dev/null; then
        return
    fi

    # Verify metrics container port renders
    local label="$chart: metrics container port (31060) renders"
    local output
    output=$(helm template test-release "$REPO_ROOT/$chart" 2>&1)
    if echo "$output" | grep -q 'containerPort: 31060'; then
        log_pass "$label"
    else
        log_fail "$label"
    fi

    # Verify --metrics-auth=kube-rbac is the default arg
    label="$chart: --metrics-auth=kube-rbac in default args"
    if echo "$output" | grep -q '\-\-metrics-auth=kube-rbac'; then
        log_pass "$label"
    else
        log_fail "$label"
    fi

    # Verify HAProxy is told to serve stats on the stat containerPort: the
    # binary defaults to 1024, while the Service and monitors target 31024
    label="$chart: --stats-port follows controller.containerPort.stat"
    if echo "$output" | grep -q '\-\-stats-port=31024' && \
       helm template test-release "$REPO_ROOT/$chart" --set controller.containerPort.stat=32024 2>&1 \
         | grep -q '\-\-stats-port=32024'; then
        log_pass "$label"
    else
        log_fail "$label"
    fi

    # Verify the ClusterRole covers Ingress support (--enable-ingress)
    label="$chart: ClusterRole grants ingresses, ingressclasses and ingresses/status"
    if echo "$output" | grep -qE '^\s+- ingresses$' && \
       echo "$output" | grep -qE '^\s+- ingressclasses$' && \
       echo "$output" | grep -qE '^\s+- ingresses/status$'; then
        log_pass "$label"
    else
        log_fail "$label"
    fi

    # Verify the ClusterRole covers Frontend and FrontendPolicy CRs and status
    label="$chart: ClusterRole grants frontends, frontendpolicies and frontendpolicies/status"
    if echo "$output" | grep -qE '^\s+- frontends$' && \
       echo "$output" | grep -qE '^\s+- frontendpolicies$' && \
       echo "$output" | grep -qE '^\s+- frontendpolicies/status$'; then
        log_pass "$label"
    else
        log_fail "$label"
    fi

    # Verify metricsAuth=none omits kube-rbac and sets none
    label="$chart: --metrics-auth=none when metricsAuth=none"
    output=$(helm template test-release "$REPO_ROOT/$chart" \
        --set controller.metricsAuth=none 2>&1)
    if echo "$output" | grep -q '\-\-metrics-auth=none' && \
       ! echo "$output" | grep -q '\-\-metrics-auth=kube-rbac'; then
        log_pass "$label"
    else
        log_fail "$label"
    fi

    # Verify metrics Service includes both stat and metrics ports when ServiceMonitor is enabled
    label="$chart: metrics Service has stat and metrics ports"
    output=$(helm template test-release "$REPO_ROOT/$chart" \
        --set controller.serviceMonitor.enabled=true \
        --api-versions monitoring.coreos.com/v1 2>&1)
    if echo "$output" | grep -A1 'name: stat' | grep -q 'port: 31024' && \
       echo "$output" | grep -A1 'name: metrics' | grep -q 'port: 31060'; then
        log_pass "$label"
    else
        log_fail "$label"
    fi

    # Verify DaemonSet also gets the metrics port and --metrics-auth flag
    if [ -f "$REPO_ROOT/$chart/templates/controller-daemonset.yaml" ]; then
        label="$chart: DaemonSet renders metrics port and --metrics-auth"
        output=$(helm template test-release "$REPO_ROOT/$chart" \
            --set controller.kind=DaemonSet 2>&1)
        if echo "$output" | grep -q 'containerPort: 31060' && \
           echo "$output" | grep -q '\-\-metrics-auth=kube-rbac'; then
            log_pass "$label"
        else
            log_fail "$label"
        fi
    fi
}

# 8. Verify ServiceMonitor/PodMonitor render correctly when API is available
test_monitoring() {
    local chart="$1"
    local values_yaml="$REPO_ROOT/$chart/values.yaml"
    local tmpl_dir="$REPO_ROOT/$chart/templates"

    if ! grep -q 'serviceMonitor:' "$values_yaml" 2>/dev/null; then
        return
    fi

    # Determine the values path for serviceMonitor.enabled
    # Some charts use controller.serviceMonitor.enabled, others use serviceMonitor.enabled
    local sm_set="controller.serviceMonitor.enabled=true"
    if grep -q '^serviceMonitor:' "$values_yaml" 2>/dev/null; then
        sm_set="serviceMonitor.enabled=true"
    fi

    # ServiceMonitor: should render when API version is available
    local label="$chart: ServiceMonitor renders with monitoring.coreos.com/v1 API"
    local output
    output=$(helm template test-release "$REPO_ROOT/$chart" \
        --set "$sm_set" \
        --api-versions monitoring.coreos.com/v1 2>&1)
    if echo "$output" | grep -q 'kind: ServiceMonitor'; then
        log_pass "$label"
    else
        log_fail "$label"
    fi

    # ServiceMonitor without API: behaviour depends on whether the chart's template
    # gates rendering on .Capabilities.APIVersions.Has "monitoring.coreos.com/v1".
    local sm_tmpl
    sm_tmpl=$(ls "$tmpl_dir"/*servicemonitor* 2>/dev/null | head -n 1)
    output=$(helm template test-release "$REPO_ROOT/$chart" \
        --set "$sm_set" 2>&1)
    if [[ -n "$sm_tmpl" ]] && grep -q 'APIVersions.Has.*monitoring.coreos.com/v1' "$sm_tmpl"; then
        label="$chart: ServiceMonitor skipped without monitoring.coreos.com/v1 API"
        if echo "$output" | grep -q 'kind: ServiceMonitor'; then
            log_fail "$label"
        else
            log_pass "$label"
        fi
    else
        label="$chart: ServiceMonitor renders without monitoring.coreos.com/v1 API"
        if echo "$output" | grep -q 'kind: ServiceMonitor'; then
            log_pass "$label"
        else
            log_fail "$label"
        fi
    fi

    # Metrics service: only test if chart has a metrics service template
    if ls "$tmpl_dir"/*service-metrics* &>/dev/null; then
        label="$chart: metrics Service created with ServiceMonitor"
        output=$(helm template test-release "$REPO_ROOT/$chart" \
            --set "$sm_set" \
            --api-versions monitoring.coreos.com/v1 2>&1)
        if echo "$output" | grep -q 'name: test-release.*-metrics'; then
            log_pass "$label"
        else
            log_fail "$label"
        fi
    fi

    # PodMonitor: only test if chart has a podmonitor template
    if ls "$tmpl_dir"/*podmonitor* &>/dev/null; then
        local pm_set="controller.podMonitor.enabled=true"
        if grep -q '^podMonitor:' "$values_yaml" 2>/dev/null; then
            pm_set="podMonitor.enabled=true"
        fi

        label="$chart: PodMonitor renders with monitoring.coreos.com/v1 API"
        output=$(helm template test-release "$REPO_ROOT/$chart" \
            --set "$pm_set" \
            --api-versions monitoring.coreos.com/v1 2>&1)
        if echo "$output" | grep -q 'kind: PodMonitor'; then
            log_pass "$label"
        else
            log_fail "$label"
        fi

        # PodMonitor: should NOT create metrics service
        label="$chart: no metrics Service with PodMonitor only"
        output=$(helm template test-release "$REPO_ROOT/$chart" \
            --set "$pm_set" \
            --api-versions monitoring.coreos.com/v1 2>&1)
        if echo "$output" | grep -q 'name: test-release.*-metrics'; then
            log_fail "$label"
        else
            log_pass "$label"
        fi
    fi
}

# 9. Run ct lint against each chart, exercising every ci/*-values.yaml file via chart-testing.
# This catches issues helm lint misses: --strict mode violations, Chart.yaml schema mismatches,
# and YAML lint problems in the ci/ values files themselves.
test_ct_lint() {
    local chart="$1"
    local ci_dir="$REPO_ROOT/$chart/ci"
    local label="$chart: ct lint (ci/ values files)"

    if [ ! -d "$ci_dir" ]; then
        return
    fi

    if ! command -v ct >/dev/null 2>&1; then
        log_skip "$label (ct not installed)"
        return
    fi

    local ct_config="$REPO_ROOT/test/ct.yaml"
    local schema="$REPO_ROOT/test/chart_schema.yaml"
    local lint_conf="$REPO_ROOT/test/lintconf.yaml"

    if [ ! -f "$ct_config" ] || [ ! -f "$schema" ] || [ ! -f "$lint_conf" ]; then
        log_skip "$label (run ./test/ct-test.sh lint once to fetch chart_schema.yaml and lintconf.yaml)"
        return
    fi

    local output
    if output=$(cd "$REPO_ROOT" && ct lint --config "$ct_config" --charts "$chart" --validate-maintainers=false 2>&1); then
        log_pass "$label"
    else
        log_fail "$label"
        echo "$output" | tail -20 | sed 's/^/    /'
    fi
}

# 10. Verify auxiliary HAProxy configuration ConfigMap, Volume, and VolumeMount stay wired together
test_auxiliary_config() {
    local chart="$1"
    local values_yaml="$REPO_ROOT/$chart/values.yaml"

    if ! grep -q '^  auxiliaryConfig:' "$values_yaml" 2>/dev/null; then
        return
    fi

    local label="$chart: auxiliary ConfigMap skipped when controller.auxiliaryConfig is empty"
    local output
    output=$(helm template test-release "$REPO_ROOT/$chart" 2>&1)
    if echo "$output" | grep -qE 'name: .*-auxiliary$'; then
        log_fail "$label"
    else
        log_pass "$label"
    fi

    output=$(helm template test-release "$REPO_ROOT/$chart" \
        --set-string 'controller.auxiliaryConfig=# minimal aux content' 2>&1)

    label="$chart: auxiliary ConfigMap renders when controller.auxiliaryConfig is set"
    if echo "$output" | grep -qE 'name: test-release-.*-auxiliary$' \
        && echo "$output" | grep -q 'haproxy-aux.cfg: |'; then
        log_pass "$label"
    else
        log_fail "$label"
    fi

    label="$chart: auxiliary config Volume, VolumeMount, and ConfigMap wire to /etc/haproxy/haproxy-aux.cfg"
    if echo "$output" | grep -q 'mountPath: /etc/haproxy/haproxy-aux.cfg' \
        && echo "$output" | grep -q 'subPath: haproxy-aux.cfg' \
        && echo "$output" | grep -q 'name: haproxy-aux-cfg'; then
        log_pass "$label"
    else
        log_fail "$label"
    fi
}

# 11. Verify LoadBalancer-only Service fields render only for type=LoadBalancer
# These cannot be covered by a ci/ values file: `ct install` and
# integration-test.sh both use `helm install --wait`, which blocks until a
# LoadBalancer Service reports status.loadBalancer.ingress. That needs
# cloud-provider-kind, which haproxy-unified-gateway cannot run alongside (it
# installs Gateway API CRDs v1.4.0, conflicting with the chart's pinned v1.3.0
# gwapijob) - see LB_CHARTS in .github/scripts/install_charts.sh.
test_loadbalancer_fields() {
    local chart="$1"
    local values_yaml="$REPO_ROOT/$chart/values.yaml"

    if ! grep -q 'loadBalancerClass:' "$values_yaml" 2>/dev/null; then
        return
    fi

    local prefix="controller.service"
    if ! grep -q '^  service:' "$values_yaml" 2>/dev/null; then
        prefix="service"
    fi

    # Default type is not LoadBalancer, so none of the fields may appear
    local label="$chart: LoadBalancer fields absent with default Service type"
    local output
    output=$(helm template test-release "$REPO_ROOT/$chart" 2>&1)
    if echo "$output" | grep -qE '^[[:space:]]+loadBalancer(IP|Class|SourceRanges):'; then
        log_fail "$label"
    else
        log_pass "$label"
    fi

    output=$(helm template test-release "$REPO_ROOT/$chart" \
        --set "${prefix}.type=LoadBalancer" \
        --set "${prefix}.loadBalancerIP=203.0.113.10" \
        --set "${prefix}.loadBalancerClass=example.com/internal-lb" \
        --set "${prefix}.loadBalancerSourceRanges[0]=192.0.2.0/24" 2>&1)

    label="$chart: loadBalancerClass renders for type=LoadBalancer"
    if echo "$output" | grep -q 'loadBalancerClass: "example.com/internal-lb"'; then
        log_pass "$label"
    else
        log_fail "$label"
    fi

    label="$chart: loadBalancerIP and loadBalancerSourceRanges render for type=LoadBalancer"
    if echo "$output" | grep -q 'loadBalancerIP: "203.0.113.10"' \
        && echo "$output" | grep -A1 'loadBalancerSourceRanges:' | grep -q '192.0.2.0/24'; then
        log_pass "$label"
    else
        log_fail "$label"
    fi

    # loadBalancerClass is meaningless outside type=LoadBalancer and the API
    # server rejects it there, so the guard must suppress it
    label="$chart: loadBalancerClass suppressed when type is not LoadBalancer"
    output=$(helm template test-release "$REPO_ROOT/$chart" \
        --set "${prefix}.type=ClusterIP" \
        --set "${prefix}.loadBalancerClass=example.com/internal-lb" 2>&1)
    if echo "$output" | grep -q 'loadBalancerClass:'; then
        log_fail "$label"
    else
        log_pass "$label"
    fi
}

# kubernetes-ingress only: topologySpreadConstraints get a default labelSelector
# matching the pods they sit in (controller vs proxy), an explicit one is kept
# as is, and extraArgs / Service annotations go through tpl without breaking
# non-string values.
test_template_rendering() {
    local chart="$1"
    [ "$chart" = "kubernetes-ingress" ] || return 0

    local tsc='[{"maxSkew":1,"topologyKey":"kubernetes.io/hostname","whenUnsatisfiable":"DoNotSchedule"}]'
    local output label

    label="$chart: topologySpreadConstraints default labelSelector matches controller pods"
    output=$(helm template test-release "$REPO_ROOT/$chart" -s templates/controller-deployment.yaml \
        --set-json "controller.topologySpreadConstraints=$tsc" 2>&1 || true)
    if echo "$output" | grep -A3 'labelSelector:' | grep -q 'app.kubernetes.io/name: kubernetes-ingress$'; then
        log_pass "$label"
    else
        log_fail "$label"
    fi

    label="$chart: topologySpreadConstraints default labelSelector matches proxy pods"
    output=$(helm template test-release "$REPO_ROOT/$chart" -s templates/controller-proxy-deployment.yaml \
        --set controller.sync.mode=fetch --set controller.sync.fetchParams.source=proxy \
        --set-json "controller.topologySpreadConstraints=$tsc" 2>&1 || true)
    if echo "$output" | grep -A3 'labelSelector:' | grep -q 'app.kubernetes.io/name: test-release-kubernetes-ingress-proxy$'; then
        log_pass "$label"
    else
        log_fail "$label"
    fi

    label="$chart: explicit topologySpreadConstraints labelSelector (incl. {}) kept, no default added"
    output=$(helm template test-release "$REPO_ROOT/$chart" -s templates/controller-deployment.yaml \
        --set-json 'controller.topologySpreadConstraints=[{"maxSkew":1,"topologyKey":"kubernetes.io/hostname","whenUnsatisfiable":"DoNotSchedule","labelSelector":{"matchLabels":{"custom":"yes"}}},{"maxSkew":1,"topologyKey":"topology.kubernetes.io/zone","whenUnsatisfiable":"ScheduleAnyway","labelSelector":{}}]' 2>&1 || true)
    if [ "$(echo "$output" | grep -c 'labelSelector:')" -eq 2 ] && echo "$output" | grep -q 'custom: "\{0,1\}yes"\{0,1\}$'; then
        log_pass "$label"
    else
        log_fail "$label"
    fi

    label="$chart: controller.service.annotations rendered with tpl, non-strings quoted"
    output=$(helm template test-release "$REPO_ROOT/$chart" -n tpl-ns -s templates/controller-service.yaml \
        --set-json 'controller.service.annotations={"a":true,"b":30,"c":"{{ .Release.Namespace }}"}' 2>&1 || true)
    if echo "$output" | grep -q 'a: "true"' && echo "$output" | grep -q 'b: "30"' \
        && echo "$output" | grep -q 'c: "tpl-ns"'; then
        log_pass "$label"
    else
        log_fail "$label"
    fi

    label="$chart: controller.extraArgs rendered with tpl, non-strings accepted"
    output=$(helm template test-release "$REPO_ROOT/$chart" -n tpl-ns -s templates/controller-deployment.yaml \
        --set-json 'controller.extraArgs=["--namespace-whitelist={{ .Release.Namespace }}",5]' 2>&1 || true)
    if echo "$output" | grep -q -- '- --namespace-whitelist=tpl-ns$' && echo "$output" | grep -q -- '- 5$'; then
        log_pass "$label"
    else
        log_fail "$label"
    fi
}

# haproxy only: with namespaceOverride no resource may stay in, or point to, the
# release namespace
test_namespace_override() {
    local chart="$1"
    [ "$chart" = "haproxy" ] || return 0

    local args=(-n release-ns --set namespaceOverride=override-ns)
    local output label

    label="$chart: HTTPRoute uses namespaceOverride"
    output=$(helm template test-release "$REPO_ROOT/$chart" "${args[@]}" -s templates/httproute.yaml \
        --set httpRoute.enabled=true 2>&1 || true)
    if echo "$output" | grep -q '^  namespace: override-ns$'; then
        log_pass "$label"
    else
        log_fail "$label"
    fi

    label="$chart: ServiceMonitor selects the namespaceOverride namespace"
    output=$(helm template test-release "$REPO_ROOT/$chart" "${args[@]}" -s templates/servicemonitor.yaml \
        --set serviceMonitor.enabled=true --api-versions monitoring.coreos.com/v1 2>&1 || true)
    if echo "$output" | grep -A1 'matchNames:' | grep -q -- '- override-ns$'; then
        log_pass "$label"
    else
        log_fail "$label"
    fi

    label="$chart: RoleBinding subject uses namespaceOverride"
    output=$(helm template test-release "$REPO_ROOT/$chart" "${args[@]}" -s templates/rolebinding.yaml \
        --kube-version 1.24.0 --set podSecurityPolicy.enabled=true 2>&1 || true)
    if echo "$output" | grep -A2 'kind: ServiceAccount' | grep -q 'namespace: override-ns$'; then
        log_pass "$label"
    else
        log_fail "$label"
    fi
}

# Verify the Deployment leaves the replica count to the autoscaler
test_autoscaler_replicas() {
    local chart="$1"
    local tmpl="controller-deployment.yaml" prefix="controller."

    if [ ! -f "$REPO_ROOT/$chart/templates/$tmpl" ]; then
        tmpl="deployment.yaml"
        prefix=""
    fi

    local label="$chart: Deployment sets replicas without an autoscaler"
    local output
    output=$(helm template test-release "$REPO_ROOT/$chart" -s "templates/$tmpl" 2>&1 || true)
    if echo "$output" | grep -q '^  replicas: '; then
        log_pass "$label"
    else
        log_fail "$label"
    fi

    local scaler
    for scaler in autoscaling keda; do
        label="$chart: Deployment omits replicas with ${prefix}${scaler}.enabled"
        output=$(helm template test-release "$REPO_ROOT/$chart" -s "templates/$tmpl" \
            --set "${prefix}${scaler}.enabled=true" \
            --set "${prefix}keda.triggers[0].type=cpu" 2>&1 || true)
        if echo "$output" | grep -q '^kind: Deployment$' && ! echo "$output" | grep -q '^  replicas: '; then
            log_pass "$label"
        else
            log_fail "$label"
        fi
    done
}

main() {
    local filter="${1:-}"

    echo -e "${BOLD}Helm Chart Local Test${NC}"
    echo "Repo: $REPO_ROOT"
    echo "Helm: $(helm version --short 2>/dev/null)"

    local charts
    read -ra charts <<< "$(find_charts "$filter")"
    echo "Charts: ${charts[*]}"

    for chart in "${charts[@]}"; do
        log_section "$chart"

        test_chart_metadata "$chart"
        test_lint "$chart"
        test_template_defaults "$chart"
        test_kind_switch "$chart"
        test_hugconf_cleanup "$chart"
        test_metrics_port "$chart"
        test_monitoring "$chart"
        test_auxiliary_config "$chart"
        test_loadbalancer_fields "$chart"
        test_template_rendering "$chart"
        test_namespace_override "$chart"
        test_autoscaler_replicas "$chart"
        test_ci_values "$chart"
        test_ct_lint "$chart"
    done

    # Summary
    log_section "Summary"
    echo -e "  ${GREEN}Passed:${NC}  $PASSED"
    echo -e "  ${RED}Failed:${NC}  $FAILED"
    echo -e "  ${YELLOW}Skipped:${NC} $SKIPPED"

    if [ ${#FAILURES[@]} -gt 0 ]; then
        echo -e "\n${RED}Failures:${NC}"
        for f in "${FAILURES[@]}"; do
            echo "  - $f"
        done
        exit 1
    fi

    echo -e "\n${GREEN}All tests passed.${NC}"
}

main "$@"
