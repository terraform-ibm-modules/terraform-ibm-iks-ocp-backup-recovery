#!/usr/bin/env bash
# Self-contained unit tests for scripts/ using mocked CLI binaries.
# Run with: ./tests/scripts/test_scripts.sh
set -euo pipefail

export IBMCLOUD_API_KEY="dummy" # pragma: allowlist secret
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PASS_COUNT=0
FAIL_COUNT=0

pass() {
  echo "  PASS: $1"
  PASS_COUNT=$((PASS_COUNT + 1))
}

fail() {
  echo "  FAIL: $1" >&2
  FAIL_COUNT=$((FAIL_COUNT + 1))
}

assert_eq() {
  local label="$1" expected="$2" actual="$3"
  if [[ "$expected" == "$actual" ]]; then
    pass "$label"
  else
    fail "$label (expected='$expected', actual='$actual')"
  fi
}

make_mock_env() {
  local dir
  dir=$(mktemp -d)
  cat > "$dir/sleep" << 'EOF'
#!/usr/bin/env bash
exit 0
EOF
  chmod +x "$dir/sleep"
  echo "$dir"
}

###############################################################################
# 1. scripts/common_utils.sh
###############################################################################
echo "=== Testing scripts/common_utils.sh ==="
# shellcheck source=scripts/common_utils.sh
source "${REPO_ROOT}/scripts/common_utils.sh"

assert_eq "brs_endpoint_host bare" "abc.us-east.backup-recovery.cloud.ibm.com" \
  "$(brs_endpoint_host "abc.us-east.backup-recovery.cloud.ibm.com")"
assert_eq "brs_endpoint_host doubled scheme + /v2/" "abc.us-east.backup-recovery.cloud.ibm.com" \
  "$(brs_endpoint_host "  https://https://abc.us-east.backup-recovery.cloud.ibm.com/v2/  ")"
assert_eq "brs_endpoint_url" "https://abc.us-east.backup-recovery.cloud.ibm.com" \
  "$(brs_endpoint_url "https://abc.us-east.backup-recovery.cloud.ibm.com/v2")"
assert_eq "brs_endpoint_service_url" "https://abc.us-east.backup-recovery.cloud.ibm.com/v2" \
  "$(brs_endpoint_service_url "abc.us-east.backup-recovery.cloud.ibm.com")"
assert_eq "brs_endpoint_url empty" "" "$(brs_endpoint_url "")"
assert_eq "get_ibmcloud_api_endpoint prod" "cloud.ibm.com" \
  "$(get_ibmcloud_api_endpoint "abc.us-south.backup-recovery.cloud.ibm.com")"
assert_eq "get_ibmcloud_api_endpoint test" "test.cloud.ibm.com" \
  "$(get_ibmcloud_api_endpoint "abc.us-east.backup-recovery.test.cloud.ibm.com")"
assert_eq "get_ibmcloud_api_endpoint private prod" "private.cloud.ibm.com" \
  "$(get_ibmcloud_api_endpoint "abc.private.us-south.backup-recovery.cloud.ibm.com")"
assert_eq "get_ibmcloud_api_endpoint private test" "private.test.cloud.ibm.com" \
  "$(get_ibmcloud_api_endpoint "abc.private.us-east.backup-recovery.test.cloud.ibm.com")"
assert_eq "private_accounts_region us-south" "us-south" "$(private_accounts_region "us-south")"
assert_eq "private_accounts_region us-east" "us-east" "$(private_accounts_region "us-east")"
assert_eq "private_accounts_region jp-tok falls back to us-south" "us-south" "$(private_accounts_region "jp-tok")"
assert_eq "private_accounts_region eu-de falls back to us-south" "us-south" "$(private_accounts_region "eu-de")"
assert_eq "private_accounts_region au-syd falls back to us-south" "us-south" "$(private_accounts_region "au-syd")"

# retry_cmd succeeds on attempt 2
RETRY_TMP=$(mktemp)
echo 0 > "$RETRY_TMP"
flaky_fn() {
  local n
  n=$(cat "$RETRY_TMP")
  echo $((n + 1)) > "$RETRY_TMP"
  [[ "$n" -ge 1 ]] && echo "ok" && return 0
  return 1
}
RETRY_OUT=$(retry_cmd 3 0 flaky_fn 2>/dev/null)
assert_eq "retry_cmd recovers on attempt 2" "ok" "$RETRY_OUT"
assert_eq "retry_cmd ran exactly 2 times" "2" "$(cat "$RETRY_TMP")"
rm -f "$RETRY_TMP"

###############################################################################
# 2. scripts/delete_auto_protect_pg.sh
###############################################################################
echo "=== Testing scripts/delete_auto_protect_pg.sh ==="

# 2a. 404 on delete exits 0 on attempt 1
MOCK_DIR=$(make_mock_env)
COUNT_FILE=$(mktemp)
echo 0 > "$COUNT_FILE"
cat > "$MOCK_DIR/ibmcloud" << EOF
#!/usr/bin/env bash
case "\$*" in
  *"protection-group delete"*)
    c=\$(cat "$COUNT_FILE")
    echo \$((c + 1)) > "$COUNT_FILE"
    echo "Protection group not found (404)" >&2
    exit 1
    ;;
  *"protection-group get"*)
    echo '{"name":"AutoProtectK8s","policyId":"p1","environment":"kKubernetes","kubernetesParams":{}}'
    exit 0
    ;;
  *"protection-group-run list"*)
    echo '{"runs":[]}'
    exit 0
    ;;
  *)
    exit 0
    ;;
esac
EOF
chmod +x "$MOCK_DIR/ibmcloud"
rc=0
PATH="$MOCK_DIR:$PATH" \
  "${REPO_ROOT}/scripts/delete_auto_protect_pg.sh" au-syd tenant/ 123:456:789 host.example.com >/dev/null 2>&1 || rc=$?
assert_eq "delete_auto_protect_pg 404 exits 0" "0" "$rc"
assert_eq "delete_auto_protect_pg 404 stops after 1 attempt" "1" "$(cat "$COUNT_FILE")"
rm -rf "$MOCK_DIR" "$COUNT_FILE"

# 2b. Persistent error retries 3 times and exits 0 (non-fatal)
MOCK_DIR=$(make_mock_env)
COUNT_FILE=$(mktemp)
echo 0 > "$COUNT_FILE"
cat > "$MOCK_DIR/ibmcloud" << EOF
#!/usr/bin/env bash
case "\$*" in
  *"protection-group delete"*)
    c=\$(cat "$COUNT_FILE")
    echo \$((c + 1)) > "$COUNT_FILE"
    echo "KInvalidRequest: source already deleted" >&2
    exit 1
    ;;
  *"protection-group get"*)
    echo '{"name":"AutoProtectK8s","policyId":"p1","environment":"kKubernetes","kubernetesParams":{}}'
    exit 0
    ;;
  *"protection-group-run list"*)
    echo '{"runs":[]}'
    exit 0
    ;;
  *)
    exit 0
    ;;
esac
EOF
chmod +x "$MOCK_DIR/ibmcloud"
rc=0
PATH="$MOCK_DIR:$PATH" \
  "${REPO_ROOT}/scripts/delete_auto_protect_pg.sh" au-syd tenant/ 123:456:789 host.example.com >/dev/null 2>&1 || rc=$?
assert_eq "delete_auto_protect_pg persistent error exits 0" "0" "$rc"
assert_eq "delete_auto_protect_pg retries 3 times" "3" "$(cat "$COUNT_FILE")"
rm -rf "$MOCK_DIR" "$COUNT_FILE"

###############################################################################
# 3. scripts/trigger_recovery.sh
###############################################################################
echo "=== Testing scripts/trigger_recovery.sh ==="

# 3a. Same-cluster recovery omits storageClass when empty
MOCK_DIR=$(make_mock_env)
PAYLOAD_FILE=$(mktemp)
cat > "$MOCK_DIR/curl" << EOF
#!/usr/bin/env bash
prev=""
for arg in "\$@"; do
  if [[ "\$prev" == "-d" ]]; then
    printf '%s' "\$arg" > "$PAYLOAD_FILE"
  fi
  prev="\$arg"
done
printf '{"id":"rec-same-123"}\n201\n'
EOF
chmod +x "$MOCK_DIR/curl"
export IAM_TOKEN="test" # pragma: allowlist secret
REC_ID=$(PATH="$MOCK_DIR:$PATH" \
  "${REPO_ROOT}/scripts/trigger_recovery.sh" \
  "https://inst.us-south.backup-recovery.cloud.ibm.com" "tenant/" "public" "inst-1" \
  "pg-1" "snap-1" "rec-name" "restored-" "" "/tmp" "[]" 2>/dev/null)
assert_eq "trigger_recovery same-cluster returns recovery_id" "rec-same-123" "$REC_ID"
assert_eq "trigger_recovery same-cluster recoverToNewSource=false" "false" \
  "$(jq -r '.kubernetesParams.recoverNamespaceParams.kubernetesTargetParams.recoveryTargetConfig.recoverToNewSource' "$PAYLOAD_FILE")"
assert_eq "trigger_recovery omits storageClass when []" "false" \
  "$(jq -r '.kubernetesParams.recoverNamespaceParams.kubernetesTargetParams | has("storageClass")' "$PAYLOAD_FILE")"

# 3b. Cross-cluster recovery includes target source ID and storageClassMapping
REC_ID=$(PATH="$MOCK_DIR:$PATH" \
  "${REPO_ROOT}/scripts/trigger_recovery.sh" \
  "https://inst.us-south.backup-recovery.cloud.ibm.com" "tenant/" "public" "inst-2" \
  "pg-1" "snap-1" "rec-xc" "restored-" "98765" "/tmp" '[{"key":"ibmc-block-silver","value":"ibmc-vpc-block-metro-5iops-tier"}]' 2>/dev/null)
unset IAM_TOKEN
assert_eq "trigger_recovery cross-cluster returns recovery_id" "rec-same-123" "$REC_ID"
assert_eq "trigger_recovery cross-cluster recoverToNewSource=true" "true" \
  "$(jq -r '.kubernetesParams.recoverNamespaceParams.kubernetesTargetParams.recoveryTargetConfig.recoverToNewSource' "$PAYLOAD_FILE")"
assert_eq "trigger_recovery cross-cluster target source id" "98765" \
  "$(jq -r '.kubernetesParams.recoverNamespaceParams.kubernetesTargetParams.recoveryTargetConfig.newSourceConfig.source.id' "$PAYLOAD_FILE")"
assert_eq "trigger_recovery cross-cluster storageClassMapping enabled" "true" \
  "$(jq -r '.kubernetesParams.recoverNamespaceParams.kubernetesTargetParams.storageClass.useStorageClassMapping' "$PAYLOAD_FILE")"
if [[ ! -f /tmp/recovery_id_inst-1.txt && ! -f /tmp/recovery_id_inst-2.txt ]]; then
  pass "trigger_recovery does not write unused /tmp/recovery_id_*.txt files"
else
  fail "trigger_recovery should not write /tmp/recovery_id_*.txt files"
fi
rm -rf "$MOCK_DIR" "$PAYLOAD_FILE" /tmp/recovery_id_inst-1.txt /tmp/recovery_id_inst-2.txt

###############################################################################
# 4. scripts/check-existing-registration.sh
###############################################################################
echo "=== Testing scripts/check-existing-registration.sh ==="

# 4a. Clean cluster -> exit 0
MOCK_DIR=$(make_mock_env)
cat > "$MOCK_DIR/kubectl" << 'EOF'
#!/usr/bin/env bash
printf 'namespace/default\nnamespace/kube-system\n'
EOF
chmod +x "$MOCK_DIR/kubectl"
rc=0
PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/check-existing-registration.sh" >/dev/null 2>&1 || rc=$?
assert_eq "check-existing-registration clean cluster exits 0" "0" "$rc"

# 4b. Existing brs-backup-agent-* namespace -> exit 1
cat > "$MOCK_DIR/kubectl" << 'EOF'
#!/usr/bin/env bash
printf 'namespace/default\nnamespace/brs-backup-agent-abc123\n'
EOF
chmod +x "$MOCK_DIR/kubectl"
rc=0
PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/check-existing-registration.sh" >/dev/null 2>&1 || rc=$?
assert_eq "check-existing-registration conflict exits 1" "1" "$rc"

# 4c. kubectl error -> fails closed (exit 1, never silently reports clean)
cat > "$MOCK_DIR/kubectl" << 'EOF'
#!/usr/bin/env bash
echo "Unable to connect to the server: dial tcp: i/o timeout" >&2
exit 1
EOF
chmod +x "$MOCK_DIR/kubectl"
rc=0
ERR_OUT=$(PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/check-existing-registration.sh" 2>&1) || rc=$?
assert_eq "check-existing-registration fails closed on kubectl error" "1" "$rc"
if grep -q "Failed to list cluster namespaces" <<< "$ERR_OUT"; then
  pass "check-existing-registration reports kubectl failure clearly"
else
  fail "check-existing-registration missing error message: ${ERR_OUT}"
fi
rm -rf "$MOCK_DIR"

###############################################################################
# 5. scripts/purge-stale-dsc-pvc.sh
###############################################################################
echo "=== Testing scripts/purge-stale-dsc-pvc.sh ==="

# 5a. Pre-install with live Running pod -> does NOT call kubectl delete
MOCK_DIR=$(make_mock_env)
DEL_MARKER=$(mktemp)
rm -f "$DEL_MARKER"
cat > "$MOCK_DIR/kubectl" << EOF
#!/usr/bin/env bash
case "\$*" in
  *"get pod"*) echo "Running" ;;
  *"delete pvc"*) touch "$DEL_MARKER" ;;
esac
EOF
chmod +x "$MOCK_DIR/kubectl"
PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/purge-stale-dsc-pvc.sh" ibm-brs-data-source-connector dsc >/dev/null 2>&1
if [[ ! -f "$DEL_MARKER" ]]; then
  pass "purge-stale-dsc-pvc preserves PVCs when live pod exists"
else
  fail "purge-stale-dsc-pvc deleted PVC while live pod was running"
fi

# 5b. Pre-install with no pod + orphaned PVC -> deletes stale PVC
cat > "$MOCK_DIR/kubectl" << EOF
#!/usr/bin/env bash
case "\$*" in
  *"get pod"*) echo "" ;;
  *"get pvc"*) echo "persistentvolumeclaim/primary-vol-dsc-0" ;;
  *"delete pvc"*) touch "$DEL_MARKER" ;;
esac
EOF
chmod +x "$MOCK_DIR/kubectl"
PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/purge-stale-dsc-pvc.sh" ibm-brs-data-source-connector dsc >/dev/null 2>&1
if [[ -f "$DEL_MARKER" ]]; then
  pass "purge-stale-dsc-pvc deletes orphaned PVC when no live pod exists"
else
  fail "purge-stale-dsc-pvc failed to delete orphaned PVC"
fi

# 5c. Destroy mode warns on RECLAIMPOLICY=Retain
rm -f "$DEL_MARKER"
cat > "$MOCK_DIR/kubectl" << EOF
#!/usr/bin/env bash
case "\$*" in
  *"get pvc -n"*) echo "persistentvolumeclaim/primary-vol-dsc-0" ;;
  *"get pvc primary-vol-dsc-0"*) echo "pvc-retain-123" ;;
  *"get pv pvc-retain-123"*) echo "Retain" ;;
  *"delete pvc"*) touch "$DEL_MARKER" ;;
esac
EOF
chmod +x "$MOCK_DIR/kubectl"
DESTROY_OUT=$(PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/purge-stale-dsc-pvc.sh" ibm-brs-data-source-connector dsc destroy 2>&1)
if [[ -f "$DEL_MARKER" ]] && grep -q "RECLAIMPOLICY=Retain" <<< "$DESTROY_OUT"; then
  pass "purge-stale-dsc-pvc destroy deletes PVC and warns on Retain PV"
else
  fail "purge-stale-dsc-pvc destroy did not delete PVC or warn on Retain PV"
fi

# 5d. Pre-install with HA pod dsc-1 live (dsc-0 absent) -> preserves PVCs
rm -f "$DEL_MARKER"
cat > "$MOCK_DIR/kubectl" << EOF
#!/usr/bin/env bash
case "\$*" in
  *"get pods"*) echo "dsc-1   Running" ;;
  *"delete pvc"*) touch "$DEL_MARKER" ;;
esac
EOF
chmod +x "$MOCK_DIR/kubectl"
PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/purge-stale-dsc-pvc.sh" ibm-brs-data-source-connector dsc >/dev/null 2>&1
if [[ ! -f "$DEL_MARKER" ]]; then
  pass "purge-stale-dsc-pvc preserves PVCs when HA pod dsc-1 is live"
else
  fail "purge-stale-dsc-pvc deleted PVC while HA pod dsc-1 was live"
fi

# 5e. Pre-install with 0 pods but StatefulSet or deployed Helm secret present -> preserves PVCs
rm -f "$DEL_MARKER"
cat > "$MOCK_DIR/kubectl" << EOF
#!/usr/bin/env bash
case "\$*" in
  *"get pods"*) echo "" ;;
  *"get statefulset"*) echo "statefulset.apps/dsc" ;;
  *"delete pvc"*) touch "$DEL_MARKER" ;;
esac
EOF
chmod +x "$MOCK_DIR/kubectl"
PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/purge-stale-dsc-pvc.sh" ibm-brs-data-source-connector dsc >/dev/null 2>&1
if [[ ! -f "$DEL_MARKER" ]]; then
  pass "purge-stale-dsc-pvc preserves PVCs when StatefulSet exists"
else
  fail "purge-stale-dsc-pvc deleted PVC while StatefulSet existed"
fi

rm -f "$DEL_MARKER"
cat > "$MOCK_DIR/kubectl" << EOF
#!/usr/bin/env bash
case "\$*" in
  *"get pods"*) echo "" ;;
  *"get statefulset"*) echo "" ;;
  *"get secret"*) echo "secret/sh.helm.release.v1.dsc.v1" ;;
  *"delete pvc"*) touch "$DEL_MARKER" ;;
esac
EOF
chmod +x "$MOCK_DIR/kubectl"
PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/purge-stale-dsc-pvc.sh" ibm-brs-data-source-connector dsc >/dev/null 2>&1
if [[ ! -f "$DEL_MARKER" ]]; then
  pass "purge-stale-dsc-pvc preserves PVCs when deployed Helm release secret exists"
else
  fail "purge-stale-dsc-pvc deleted PVC while deployed Helm release secret existed"
fi

# 5f. Pre-install kubectl API error -> fails closed (non-zero exit, zero deletions)
rm -f "$DEL_MARKER"
cat > "$MOCK_DIR/kubectl" << EOF
#!/usr/bin/env bash
case "\$*" in
  *"get pods"*) echo "Unable to connect to the server: dial tcp timeout" >&2; exit 1 ;;
  *"delete pvc"*) touch "$DEL_MARKER" ;;
esac
EOF
chmod +x "$MOCK_DIR/kubectl"
rc=0
PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/purge-stale-dsc-pvc.sh" ibm-brs-data-source-connector dsc >/dev/null 2>&1 || rc=$?
if [[ "$rc" -ne 0 && ! -f "$DEL_MARKER" ]]; then
  pass "purge-stale-dsc-pvc fails closed on kubectl error without deleting PVCs"
else
  fail "purge-stale-dsc-pvc did not fail closed on kubectl error (rc=${rc})"
fi

# 5g. Pre-install deletes ONLY matched primary-vol-dsc-* PVC names (not unrelated PVCs)
DEL_ARGS_FILE=$(mktemp)
rm -f "$DEL_ARGS_FILE"
cat > "$MOCK_DIR/kubectl" << EOF
#!/usr/bin/env bash
case "\$*" in
  *"get pods"*) echo "" ;;
  *"get statefulset"*) echo "" ;;
  *"get secret"*) echo "" ;;
  *"get pvc"*) printf "persistentvolumeclaim/primary-vol-dsc-0\npersistentvolumeclaim/other-app-pvc\n" ;;
  *"delete pvc"*) echo "\$*" > "$DEL_ARGS_FILE" ;;
esac
EOF
chmod +x "$MOCK_DIR/kubectl"
PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/purge-stale-dsc-pvc.sh" ibm-brs-data-source-connector dsc >/dev/null 2>&1
DEL_ARGS=$(cat "$DEL_ARGS_FILE" 2>/dev/null || echo "")
if grep -q "primary-vol-dsc-0" <<< "$DEL_ARGS" && ! grep -q "other-app-pvc" <<< "$DEL_ARGS" && ! grep -q -- "-l app.kubernetes.io/instance=" <<< "$DEL_ARGS"; then
  pass "purge-stale-dsc-pvc deletes only matched primary-vol-dsc-* PVC names"
else
  fail "purge-stale-dsc-pvc unexpected delete args: ${DEL_ARGS}"
fi
rm -rf "$MOCK_DIR" "$DEL_MARKER" "$DEL_ARGS_FILE"

###############################################################################
# 6. scripts/patch-datamover-tolerations.sh (COV-10)
###############################################################################
echo "=== Testing scripts/patch-datamover-tolerations.sh ==="

# 6a. Empty tolerations -> skips without invoking kubectl
MOCK_DIR=$(make_mock_env)
PATCH_MARKER=$(mktemp)
rm -f "$PATCH_MARKER"
cat > "$MOCK_DIR/kubectl" << EOF
#!/usr/bin/env bash
touch "$PATCH_MARKER"
EOF
chmod +x "$MOCK_DIR/kubectl"
rc=0
PATH="$MOCK_DIR:$PATH" BINARIES_PATH="$MOCK_DIR" TOLERATIONS_JSON="[]" \
  "${REPO_ROOT}/scripts/patch-datamover-tolerations.sh" >/dev/null 2>&1 || rc=$?
assert_eq "patch-datamover-tolerations empty array exits 0" "0" "$rc"
if [[ ! -f "$PATCH_MARKER" ]]; then
  pass "patch-datamover-tolerations empty array skips kubectl"
else
  fail "patch-datamover-tolerations invoked kubectl on empty tolerations"
fi

# 6b. Custom tolerations -> merges with existing BRS-native tolerations & patches cohesity-dm
PATCH_OUT=$(mktemp)
KUBECTL_ARGS_OUT=$(mktemp)
cat > "$MOCK_DIR/kubectl" << EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$KUBECTL_ARGS_OUT"
case "\$*" in
  *"get ds -A"*) echo "brs-backup-agent-test123" ;;
  *"get ds cohesity-dm"*) printf '{"spec":{"template":{"spec":{"tolerations":[{"key":"node.kubernetes.io/not-ready","operator":"Exists"}]}}}}\n' ;;
  *"patch ds cohesity-dm"*)
    prev=""
    for arg in "\$@"; do
      if [[ "\$prev" == "-p" ]]; then
        printf '%s' "\$arg" > "$PATCH_OUT"
      fi
      prev="\$arg"
    done
    exit 0
    ;;
esac
EOF
chmod +x "$MOCK_DIR/kubectl"
rc=0
PATH="$MOCK_DIR:$PATH" BINARIES_PATH="$MOCK_DIR" \
  TOLERATIONS_JSON='[{"key":"workload","operator":"Equal","value":"gpu","effect":"NoSchedule"}]' \
  "${REPO_ROOT}/scripts/patch-datamover-tolerations.sh" >/dev/null 2>&1 || rc=$?
assert_eq "patch-datamover-tolerations kubectl patch exits 0" "0" "$rc"
assert_eq "patch-datamover-tolerations preserves existing toleration count" "2" \
  "$(jq '.spec.template.spec.tolerations | length' "$PATCH_OUT")"
assert_eq "patch-datamover-tolerations preserves existing toleration key" "node.kubernetes.io/not-ready" \
  "$(jq -r '.spec.template.spec.tolerations[0].key' "$PATCH_OUT")"
assert_eq "patch-datamover-tolerations merges desired toleration key" "workload" \
  "$(jq -r '.spec.template.spec.tolerations[1].key' "$PATCH_OUT")"
assert_eq "patch-datamover-tolerations payload effect" "NoSchedule" \
  "$(jq -r '.spec.template.spec.tolerations[1].effect' "$PATCH_OUT")"
if grep -q -- "--request-timeout=10s" "$KUBECTL_ARGS_OUT"; then
  pass "patch-datamover-tolerations passes --request-timeout=10s to kubectl"
else
  fail "patch-datamover-tolerations did not pass --request-timeout=10s to kubectl"
fi
if ! grep -q -- "--token=" "$KUBECTL_ARGS_OUT"; then
  pass "patch-datamover-tolerations does not expose --token on kubectl argv"
else
  fail "patch-datamover-tolerations exposed --token on kubectl argv"
fi
if grep -q -- "--field-selector=metadata.name=cohesity-dm" "$KUBECTL_ARGS_OUT" \
  && ! grep -q -- "-l name=cohesity-dm" "$KUBECTL_ARGS_OUT"; then
  pass "patch-datamover-tolerations matches cohesity-dm DaemonSet by metadata.name (not labels)"
else
  fail "patch-datamover-tolerations did not use --field-selector=metadata.name=cohesity-dm: $(cat "$KUBECTL_ARGS_OUT")"
fi
rm -f "$KUBECTL_ARGS_OUT"

# 6c. kubectl patch failure falls back to direct Kubernetes REST API PATCH
cat > "$MOCK_DIR/kubectl" << 'EOF'
#!/usr/bin/env bash
case "$*" in
  *"get ds -A"*) echo "brs-backup-agent-test123" ;;
  *"get ds cohesity-dm"*) printf '{"spec":{"template":{"spec":{"tolerations":[]}}}}\n' ;;
  *"patch ds"*) exit 1 ;;
esac
EOF
chmod +x "$MOCK_DIR/kubectl"
cat > "$MOCK_DIR/curl" << 'EOF'
#!/usr/bin/env bash
printf '200'
EOF
chmod +x "$MOCK_DIR/curl"
rc=0
export CLUSTER_TOKEN="test" # pragma: allowlist secret
PATH="$MOCK_DIR:$PATH" BINARIES_PATH="$MOCK_DIR" \
  CLUSTER_ENDPOINT="https://mock-k8s.example.com:30000" \
  TOLERATIONS_JSON='[{"operator":"Exists"}]' \
  "${REPO_ROOT}/scripts/patch-datamover-tolerations.sh" >/dev/null 2>&1 || rc=$?
unset CLUSTER_TOKEN
assert_eq "patch-datamover-tolerations REST fallback exits 0 on HTTP 200" "0" "$rc"
rm -rf "$MOCK_DIR" "$PATCH_MARKER" "$PATCH_OUT"

###############################################################################
# 7. cancel_pg_runs.sh (mock ibmcloud + no-op sleep)
###############################################################################
echo "--- 7. cancel_pg_runs.sh ---"
MOCK_DIR=$(mktemp -d)
cat > "$MOCK_DIR/sleep" << 'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$MOCK_DIR/sleep"

# 7a. Missing arguments exits non-zero
rc=0
"${REPO_ROOT}/scripts/cancel_pg_runs.sh" "us-south" >/dev/null 2>&1 || rc=$?
assert_eq "cancel_pg_runs missing args exits 1" "1" "$rc"

# 7b. Active backup + archival run -> pauses PG with --kubernetes-params, cancels
#     both localTaskId and non-Canceling archivalTaskId in one call, then exits 0
CANCEL_STATE=$(mktemp)
CANCEL_PAYLOAD=$(mktemp)
PAUSE_ARGS=$(mktemp)
echo "0" > "$CANCEL_STATE"
cat > "$MOCK_DIR/ibmcloud" << EOF
#!/usr/bin/env bash
case "\$*" in
  login*|"backup-recovery config set"*) exit 0 ;;
  *"protection-group get"*)
    echo '{"name":"test-pg","policyId":"pol-1","environment":"kKubernetes","kubernetesParams":{"objects":[{"id":1}]}}'
    exit 0 ;;
  *"protection-group update"*)
    printf '%s\n' "\$*" > "$PAUSE_ARGS"
    exit 0 ;;
  *"protection-group-run list"*)
    n=\$(cat "$CANCEL_STATE")
    n=\$((n + 1))
    echo "\$n" > "$CANCEL_STATE"
    # First two calls (backup + archival in check_and_cancel) return an active run;
    # subsequent calls (has_active_work) return empty runs (terminal).
    if [[ "\$n" -le 2 ]]; then
      if [[ "\$*" == *"--local-backup-run-status"* ]]; then
        echo '{"runs":[{"id":"run-42","status":"Running","localBackupInfo":{"localTaskId":"local-1"}}]}'
      else
        echo '{"runs":[{"id":"run-42","archivalInfo":{"archivalTargetResults":[{"archivalTaskId":"arch-1","status":"Running"},{"archivalTaskId":"arch-2","status":"Canceling"}]}}]}'
      fi
    else
      echo '{"runs":[]}'
    fi
    exit 0 ;;
  *"protection-group-run perform-action"*)
    prev=""
    for arg in "\$@"; do
      if [[ "\$prev" == "--cancel-params" ]]; then
        printf '%s' "\$arg" > "$CANCEL_PAYLOAD"
      fi
      prev="\$arg"
    done
    exit 0 ;;
esac
EOF
chmod +x "$MOCK_DIR/ibmcloud"

rc=0
export IBMCLOUD_API_KEY="test" # pragma: allowlist secret
PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/cancel_pg_runs.sh" \
  "us-south" "tenant1/" "cluster1/::123:456:789" \
  "https://inst.us-south.backup-recovery.cloud.ibm.com/v2" >/dev/null 2>&1 || rc=$?
unset IBMCLOUD_API_KEY
assert_eq "cancel_pg_runs active run cancel flow exits 0" "0" "$rc"
if [[ "$(cat "$PAUSE_ARGS")" == *"--kubernetes-params"* ]]; then
  pass "cancel_pg_runs pause passes --kubernetes-params"
else
  fail "cancel_pg_runs pause missing --kubernetes-params: $(cat "$PAUSE_ARGS")"
fi
assert_eq "cancel_pg_runs cancel payload runId" "run-42" "$(jq -r '.[0].runId' "$CANCEL_PAYLOAD")"
assert_eq "cancel_pg_runs cancel payload localTaskId" "local-1" "$(jq -r '.[0].localTaskId' "$CANCEL_PAYLOAD")"
assert_eq "cancel_pg_runs cancel skips already-Canceling archival task" "1" "$(jq -r '.[0].archivalTaskId | length' "$CANCEL_PAYLOAD")"
assert_eq "cancel_pg_runs cancel includes active archivalTaskId" "arch-1" "$(jq -r '.[0].archivalTaskId[0]' "$CANCEL_PAYLOAD")"

# 7c. No active runs -> pauses PG, settles, and exits 0 without perform-action
CANCEL_CALLED=$(mktemp)
rm -f "$CANCEL_CALLED"
cat > "$MOCK_DIR/ibmcloud" << EOF
#!/usr/bin/env bash
case "\$*" in
  login*|"backup-recovery config set"*|"backup-recovery protection-group update"*) exit 0 ;;
  *"protection-group get"*)
    echo '{"name":"idle-pg","policyId":"pol-1","environment":"kKubernetes","kubernetesParams":{"objects":[]}}'
    exit 0 ;;
  *"protection-group-run list"*)
    echo '{"runs":[]}'
    exit 0 ;;
  *"protection-group-run perform-action"*)
    touch "$CANCEL_CALLED"
    exit 0 ;;
esac
EOF
chmod +x "$MOCK_DIR/ibmcloud"
rc=0
export IBMCLOUD_API_KEY="test" # pragma: allowlist secret
PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/cancel_pg_runs.sh" \
  "us-south" "tenant1/" "cluster1/::123:456:789" \
  "inst.us-south.backup-recovery.cloud.ibm.com" >/dev/null 2>&1 || rc=$?
unset IBMCLOUD_API_KEY
assert_eq "cancel_pg_runs no active runs exits 0" "0" "$rc"
if [[ ! -f "$CANCEL_CALLED" ]]; then
  pass "cancel_pg_runs skips perform-action when no active runs"
else
  fail "cancel_pg_runs unexpectedly invoked perform-action with no active runs"
fi
rm -rf "$MOCK_DIR" "$CANCEL_STATE" "$CANCEL_PAYLOAD" "$PAUSE_ARGS" "$CANCEL_CALLED"

###############################################################################
# 8. wait_for_backup_run.sh (empty PG ID guard & auto-protect PG discovery)
###############################################################################
echo "--- 8. wait_for_backup_run.sh ---"
MOCK_DIR=$(mktemp -d)
cat > "$MOCK_DIR/sleep" << 'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$MOCK_DIR/sleep"

# 8a. Empty PROTECTION_GROUP_ID without BRS_SOURCE_ID fails fast with exit 1
rc=0
export IBMCLOUD_API_KEY="test" # pragma: allowlist secret
PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/wait_for_backup_run.sh" \
  "https://inst.au-syd.backup-recovery.cloud.ibm.com" "tenant1/" "public" "inst-guid" \
  "" "1" "1" "/tmp" >/dev/null 2>&1 || rc=$?
unset IBMCLOUD_API_KEY
assert_eq "wait_for_backup_run empty PG ID without BRS_SOURCE_ID exits 1" "1" "$rc"

# 8b. Empty PROTECTION_GROUP_ID WITH BRS_SOURCE_ID discovers AutoProtectK8s PG
#     from /v2/data-protect/sources/registrations/<sid> and returns snapshot JSON
cat > "$MOCK_DIR/curl" << 'EOF'
#!/usr/bin/env bash
url=""
for arg in "$@"; do
  if [[ "$arg" == http* ]]; then
    url="$arg"
  fi
done
case "$url" in
  *"iam.cloud.ibm.com/identity/token"*)
    printf '{"access_token":"mock-iam-token"}\n200' ;;
  *"/sources/registrations/19714"*)
    printf '{"kubernetesParams":{"autoProtectConfig":{"protectionGroupId":"111:222:333"}}}\n200' ;;
  *"/protection-groups/111:222:333/runs"*)
    printf '{"runs":[{"id":"run-99","localBackupInfo":{"status":"Succeeded","snapshotInfo":{"snapshotId":"snap-ap-001"}}}]}\n200' ;;
  *)
    printf '{}\n404' ;;
esac
EOF
chmod +x "$MOCK_DIR/curl"

rc=0
export IBMCLOUD_API_KEY="test" # pragma: allowlist secret
wait_out=$(PATH="$MOCK_DIR:$PATH" BRS_SOURCE_ID="19714" "${REPO_ROOT}/scripts/wait_for_backup_run.sh" \
  "https://inst.au-syd.backup-recovery.cloud.ibm.com" "tenant1/" "public" "inst-guid" \
  "" "1" "1" "/tmp" 2>/dev/null) || rc=$?
unset IBMCLOUD_API_KEY
assert_eq "wait_for_backup_run auto-protect discovery exits 0" "0" "$rc"
assert_eq "wait_for_backup_run auto-protect discovery snapshot_id" "snap-ap-001" "$(echo "$wait_out" | jq -r '.snapshot_id')"
assert_eq "wait_for_backup_run auto-protect discovery pg_id" "111:222:333" "$(echo "$wait_out" | jq -r '.protection_group_id')"

# 8c. Fallback discovery via /v2/data-protect/protection-groups?environments=kKubernetes...
#     matching kubernetesParams.sourceId + transient HTTP 503 retry on first runs poll
POLL_COUNT_FILE="$MOCK_DIR/poll_count"
echo "0" > "$POLL_COUNT_FILE"
cat > "$MOCK_DIR/curl" << EOF
#!/usr/bin/env bash
url=""
for arg in "\$@"; do
  if [[ "\$arg" == http* ]]; then
    url="\$arg"
  fi
done
case "\$url" in
  *"iam.cloud.ibm.com/identity/token"*)
    printf '{"access_token":"mock-iam-token"}\n200' ;;
  *"/sources/registrations/29999"*)
    printf '{"kubernetesParams":{}}\n200' ;;
  *"/protection-groups?environments=kKubernetes&isDeleted=false&isActive=true"*)
    printf '{"protectionGroups":[{"id":"444:555:666","name":"AutoProtectK8s-29999","kubernetesParams":{"sourceId":29999}}]}\n200' ;;
  *"/protection-groups/444:555:666/runs"*)
    c=\$(cat "$POLL_COUNT_FILE")
    c=\$((c + 1))
    echo "\$c" > "$POLL_COUNT_FILE"
    if [[ "\$c" -eq 1 ]]; then
      printf '{"error":"temporary unavailable"}\n503'
    else
      printf '{"runs":[{"id":"run-100","localBackupInfo":{"status":"Succeeded","snapshotInfo":{"snapshotId":"snap-ap-fallback-002"}}}]}\n200'
    fi ;;
  *)
    printf '{}\n404' ;;
esac
EOF
chmod +x "$MOCK_DIR/curl"

rc=0
export IBMCLOUD_API_KEY="test" # pragma: allowlist secret
wait_out=$(PATH="$MOCK_DIR:$PATH" BRS_SOURCE_ID="29999" "${REPO_ROOT}/scripts/wait_for_backup_run.sh" \
  "https://inst.au-syd.backup-recovery.cloud.ibm.com" "tenant1/" "public" "inst-guid" \
  "" "1" "1" "/tmp" 2>/dev/null) || rc=$?
unset IBMCLOUD_API_KEY
assert_eq "wait_for_backup_run fallback PG discovery + 503 retry exits 0" "0" "$rc"
assert_eq "wait_for_backup_run fallback snapshot_id" "snap-ap-fallback-002" "$(echo "$wait_out" | jq -r '.snapshot_id')"
assert_eq "wait_for_backup_run fallback pg_id" "444:555:666" "$(echo "$wait_out" | jq -r '.protection_group_id')"
assert_eq "wait_for_backup_run retried after 503" "2" "$(cat "$POLL_COUNT_FILE")"

# 8d. SucceededWithWarning status (common on AutoProtectK8s runs) is accepted
cat > "$MOCK_DIR/curl" << 'EOF'
#!/usr/bin/env bash
url=""
for arg in "$@"; do
  if [[ "$arg" == http* ]]; then
    url="$arg"
  fi
done
case "$url" in
  *"iam.cloud.ibm.com/identity/token"*)
    printf '{"access_token":"mock-iam-token"}\n200' ;;
  *"/protection-groups/777:888:999/runs"*)
    printf '{"runs":[{"id":"run-warn","objects":[{"archivalInfo":{"archivalTargetResults":[{"status":"SucceededWithWarning","snapshotId":"snap-warn-003"}]}}]}]}\n200' ;;
  *)
    printf '{}\n404' ;;
esac
EOF
chmod +x "$MOCK_DIR/curl"

rc=0
export IBMCLOUD_API_KEY="test" # pragma: allowlist secret
wait_out=$(PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/wait_for_backup_run.sh" \
  "https://inst.au-syd.backup-recovery.cloud.ibm.com" "tenant1/" "public" "inst-guid" \
  "tenant1/::777:888:999" "1" "1" "/tmp" 2>/dev/null) || rc=$?
unset IBMCLOUD_API_KEY
assert_eq "wait_for_backup_run SucceededWithWarning exits 0" "0" "$rc"
assert_eq "wait_for_backup_run SucceededWithWarning snapshot_id" "snap-warn-003" "$(echo "$wait_out" | jq -r '.snapshot_id')"

# 8e. IGNORE_SNAPSHOT_ID skips the previous snapshot ID and waits for a newer run
IGNORE_POLL_FILE="$MOCK_DIR/ignore_poll_count"
echo "0" > "$IGNORE_POLL_FILE"
cat > "$MOCK_DIR/curl" << EOF
#!/usr/bin/env bash
url=""
for arg in "\$@"; do
  if [[ "\$arg" == http* ]]; then
    url="\$arg"
  fi
done
case "\$url" in
  *"iam.cloud.ibm.com/identity/token"*)
    printf '{"access_token":"mock-iam-token"}\n200' ;;
  *"/protection-groups/777:888:999/runs"*)
    c=\$(cat "$IGNORE_POLL_FILE")
    c=\$((c + 1))
    echo "\$c" > "$IGNORE_POLL_FILE"
    if [[ "\$c" -eq 1 ]]; then
      printf '{"runs":[{"id":"run-old","objects":[{"archivalInfo":{"archivalTargetResults":[{"status":"Succeeded","snapshotId":"snap-old-001"}]}}]}]}\n200'
    else
      printf '{"runs":[{"id":"run-new","objects":[{"archivalInfo":{"archivalTargetResults":[{"status":"Succeeded","snapshotId":"snap-new-002"}]}}]},{"id":"run-old","objects":[{"archivalInfo":{"archivalTargetResults":[{"status":"Succeeded","snapshotId":"snap-old-001"}]}}]}]}\n200'
    fi ;;
  *)
    printf '{}\n404' ;;
esac
EOF
chmod +x "$MOCK_DIR/curl"

rc=0
export IBMCLOUD_API_KEY="test" # pragma: allowlist secret
wait_out=$(PATH="$MOCK_DIR:$PATH" IGNORE_SNAPSHOT_ID="snap-old-001" "${REPO_ROOT}/scripts/wait_for_backup_run.sh" \
  "https://inst.au-syd.backup-recovery.cloud.ibm.com" "tenant1/" "public" "inst-guid" \
  "tenant1/::777:888:999" "1" "1" "/tmp" 2>/dev/null) || rc=$?
unset IBMCLOUD_API_KEY
assert_eq "wait_for_backup_run IGNORE_SNAPSHOT_ID exits 0" "0" "$rc"
assert_eq "wait_for_backup_run IGNORE_SNAPSHOT_ID returns newer snapshot_id" "snap-new-002" "$(echo "$wait_out" | jq -r '.snapshot_id')"
assert_eq "wait_for_backup_run IGNORE_SNAPSHOT_ID returns matching run_id" "run-new" "$(echo "$wait_out" | jq -r '.run_id')"
assert_eq "wait_for_backup_run IGNORE_SNAPSHOT_ID polled twice" "2" "$(cat "$IGNORE_POLL_FILE")"

# 8e2. IGNORE_SNAPSHOT_ID does NOT fall back to a sibling local snapshot or runs[1] while runs[0] is active
MULTI_POLL_FILE="$MOCK_DIR/multi_poll_count"
echo "0" > "$MULTI_POLL_FILE"
cat > "$MOCK_DIR/curl" << EOF
#!/usr/bin/env bash
url=""
for arg in "\$@"; do
  if [[ "\$arg" == http* ]]; then
    url="\$arg"
  fi
done
case "\$url" in
  *"iam.cloud.ibm.com/identity/token"*)
    printf '{"access_token":"mock-iam-token"}\n200' ;;
  *"/protection-groups/777:888:999/runs"*)
    c=\$(cat "$MULTI_POLL_FILE")
    c=\$((c + 1))
    echo "\$c" > "$MULTI_POLL_FILE"
    if [[ "\$c" -eq 1 ]]; then
      # Poll 1: runs[0] is active; runs[1] has BOTH archival (ignored) and local snapshots
      printf '{"runs":[{"id":"run-2-active","status":"Running","objects":[]},{"id":"run-1-old","status":"Succeeded","objects":[{"object":{"name":"my-app"},"archivalInfo":{"archivalTargetResults":[{"status":"Succeeded","snapshotId":"snap-arch-1"}]},"localSnapshotInfo":{"snapshotInfo":{"status":"Succeeded","snapshotId":"snap-local-1"}}}]}]}\n200'
    else
      # Poll 2: runs[0] completes with snap-arch-2
      printf '{"runs":[{"id":"run-2-active","status":"Succeeded","objects":[{"object":{"name":"my-app"},"archivalInfo":{"archivalTargetResults":[{"status":"Succeeded","snapshotId":"snap-arch-2"}]}}]},{"id":"run-1-old","status":"Succeeded","objects":[{"object":{"name":"my-app"},"archivalInfo":{"archivalTargetResults":[{"status":"Succeeded","snapshotId":"snap-arch-1"}]},"localSnapshotInfo":{"snapshotInfo":{"status":"Succeeded","snapshotId":"snap-local-1"}}}]}]}\n200'
    fi ;;
  *)
    printf '{}\n404' ;;
esac
EOF
chmod +x "$MOCK_DIR/curl"

rc=0
export IBMCLOUD_API_KEY="test" # pragma: allowlist secret
wait_out=$(PATH="$MOCK_DIR:$PATH" IGNORE_SNAPSHOT_ID="snap-arch-1" "${REPO_ROOT}/scripts/wait_for_backup_run.sh" \
  "https://inst.au-syd.backup-recovery.cloud.ibm.com" "tenant1/" "public" "inst-guid" \
  "tenant1/::777:888:999" "1" "1" "/tmp" 2>/dev/null) || rc=$?
unset IBMCLOUD_API_KEY
assert_eq "wait_for_backup_run active runs[0] + multi-snapshot runs[1] exits 0" "0" "$rc"
assert_eq "wait_for_backup_run does not leak runs[1] sibling snapshot" "snap-arch-2" "$(echo "$wait_out" | jq -r '.snapshot_id')"
assert_eq "wait_for_backup_run returns run_id matching completed runs[0]" "run-2-active" "$(echo "$wait_out" | jq -r '.run_id')"
assert_eq "wait_for_backup_run polled twice for active runs[0]" "2" "$(cat "$MULTI_POLL_FILE")"

# 8f. Running auto-protect run with one failed object does NOT abort mid-run;
#     succeeds once the run completes SucceededWithWarning with a valid snapshot
PARTIAL_POLL_FILE="$MOCK_DIR/partial_poll_count"
echo "0" > "$PARTIAL_POLL_FILE"
cat > "$MOCK_DIR/curl" << EOF
#!/usr/bin/env bash
url=""
for arg in "\$@"; do
  if [[ "\$arg" == http* ]]; then
    url="\$arg"
  fi
done
case "\$url" in
  *"iam.cloud.ibm.com/identity/token"*)
    printf '{"access_token":"mock-iam-token"}\n200' ;;
  *"/protection-groups/777:888:999/runs"*)
    c=\$(cat "$PARTIAL_POLL_FILE")
    c=\$((c + 1))
    echo "\$c" > "$PARTIAL_POLL_FILE"
    if [[ "\$c" -eq 1 ]]; then
      printf '{"runs":[{"id":"run-partial","localBackupInfo":{"status":"Running"},"objects":[{"archivalInfo":{"archivalTargetResults":[{"status":"Failed"}]}}]}]}\n200'
    else
      printf '{"runs":[{"id":"run-partial","localBackupInfo":{"status":"SucceededWithWarning"},"objects":[{"archivalInfo":{"archivalTargetResults":[{"status":"Failed"}]}},{"archivalInfo":{"archivalTargetResults":[{"status":"Succeeded","snapshotId":"snap-ap-partial-004"}]}}]}]}\n200'
    fi ;;
  *)
    printf '{}\n404' ;;
esac
EOF
chmod +x "$MOCK_DIR/curl"

rc=0
export IBMCLOUD_API_KEY="test" # pragma: allowlist secret
wait_out=$(PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/wait_for_backup_run.sh" \
  "https://inst.au-syd.backup-recovery.cloud.ibm.com" "tenant1/" "public" "inst-guid" \
  "tenant1/::777:888:999" "1" "1" "/tmp" 2>/dev/null) || rc=$?
unset IBMCLOUD_API_KEY
assert_eq "wait_for_backup_run partial running object failure exits 0" "0" "$rc"
assert_eq "wait_for_backup_run partial running object failure snapshot_id" "snap-ap-partial-004" "$(echo "$wait_out" | jq -r '.snapshot_id')"
assert_eq "wait_for_backup_run partial running object failure polled twice" "2" "$(cat "$PARTIAL_POLL_FILE")"

# 8g. Terminal Failed run exits 1
cat > "$MOCK_DIR/curl" << 'EOF'
#!/usr/bin/env bash
url=""
for arg in "$@"; do
  if [[ "$arg" == http* ]]; then
    url="$arg"
  fi
done
case "$url" in
  *"iam.cloud.ibm.com/identity/token"*)
    printf '{"access_token":"mock-iam-token"}\n200' ;;
  *"/protection-groups/777:888:999/runs"*)
    printf '{"runs":[{"id":"run-failed","localBackupInfo":{"status":"Failed"}}]}\n200' ;;
  *)
    printf '{}\n404' ;;
esac
EOF
chmod +x "$MOCK_DIR/curl"

rc=0
export IBMCLOUD_API_KEY="test" # pragma: allowlist secret
PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/wait_for_backup_run.sh" \
  "https://inst.au-syd.backup-recovery.cloud.ibm.com" "tenant1/" "public" "inst-guid" \
  "tenant1/::777:888:999" "1" "1" "/tmp" >/dev/null 2>&1 || rc=$?
unset IBMCLOUD_API_KEY
assert_eq "wait_for_backup_run terminal Failed exits 1" "1" "$rc"

# 8h. Active Running auto-protect run with one Succeeded object and one Running
#     object does NOT return the unrelated snapshot mid-run; waits for completion
ACTIVE_SNAP_POLL_FILE="$MOCK_DIR/active_snap_poll_count"
echo "0" > "$ACTIVE_SNAP_POLL_FILE"
cat > "$MOCK_DIR/curl" << EOF
#!/usr/bin/env bash
url=""
for arg in "\$@"; do
  if [[ "\$arg" == http* ]]; then
    url="\$arg"
  fi
done
case "\$url" in
  *"iam.cloud.ibm.com/identity/token"*)
    printf '{"access_token":"mock-iam-token"}\n200' ;;
  *"/protection-groups/777:888:999/runs"*)
    c=\$(cat "$ACTIVE_SNAP_POLL_FILE")
    c=\$((c + 1))
    echo "\$c" > "$ACTIVE_SNAP_POLL_FILE"
    if [[ "\$c" -eq 1 ]]; then
      printf '{"runs":[{"id":"run-active","localBackupInfo":{"status":"Running"},"objects":[{"archivalInfo":{"archivalTargetResults":[{"status":"Succeeded","snapshotId":"snap-unrelated-001"}]}},{"archivalInfo":{"archivalTargetResults":[{"status":"Running"}]}}]}]}\n200'
    else
      printf '{"runs":[{"id":"run-active","localBackupInfo":{"status":"Succeeded"},"objects":[{"archivalInfo":{"archivalTargetResults":[{"status":"Succeeded","snapshotId":"snap-unrelated-001"}]}},{"archivalInfo":{"archivalTargetResults":[{"status":"Succeeded","snapshotId":"snap-target-002"}]}}]}]}\n200'
    fi ;;
  *)
    printf '{}\n404' ;;
esac
EOF
chmod +x "$MOCK_DIR/curl"

rc=0
export IBMCLOUD_API_KEY="test" # pragma: allowlist secret
wait_out=$(PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/wait_for_backup_run.sh" \
  "https://inst.au-syd.backup-recovery.cloud.ibm.com" "tenant1/" "public" "inst-guid" \
  "tenant1/::777:888:999" "1" "1" "/tmp" 2>/dev/null) || rc=$?
unset IBMCLOUD_API_KEY
assert_eq "wait_for_backup_run waits for active run with partial succeeded object" "0" "$rc"
assert_eq "wait_for_backup_run active run polled twice before returning" "2" "$(cat "$ACTIVE_SNAP_POLL_FILE")"

# 8i. CloudArchiveDirect failure (localBackupInfo=Succeeded without snapshotId,
#     all archival targets Failed) fails fast with exit 1
cat > "$MOCK_DIR/curl" << 'EOF'
#!/usr/bin/env bash
url=""
for arg in "$@"; do
  if [[ "$arg" == http* ]]; then
    url="$arg"
  fi
done
case "$url" in
  *"iam.cloud.ibm.com/identity/token"*)
    printf '{"access_token":"mock-iam-token"}\n200' ;;
  *"/protection-groups/777:888:999/runs"*)
    printf '{"runs":[{"id":"run-cad-fail","localBackupInfo":{"status":"Succeeded"},"archivalInfo":{"archivalTargetResults":[{"status":"Failed"}]},"objects":[{"archivalInfo":{"archivalTargetResults":[{"status":"Failed"}]}}]}]}\n200' ;;
  *)
    printf '{}\n404' ;;
esac
EOF
chmod +x "$MOCK_DIR/curl"

rc=0
export IBMCLOUD_API_KEY="test" # pragma: allowlist secret
PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/wait_for_backup_run.sh" \
  "https://inst.au-syd.backup-recovery.cloud.ibm.com" "tenant1/" "public" "inst-guid" \
  "tenant1/::777:888:999" "1" "1" "/tmp" >/dev/null 2>&1 || rc=$?
unset IBMCLOUD_API_KEY
assert_eq "wait_for_backup_run CloudArchiveDirect total archival failure exits 1" "1" "$rc"

# 8j. OnHold run with one failed object does NOT abort mid-run; waits for completion
ONHOLD_POLL_FILE="$MOCK_DIR/onhold_poll_count"
echo "0" > "$ONHOLD_POLL_FILE"
cat > "$MOCK_DIR/curl" << EOF
#!/usr/bin/env bash
url=""
for arg in "\$@"; do
  if [[ "\$arg" == http* ]]; then
    url="\$arg"
  fi
done
case "\$url" in
  *"iam.cloud.ibm.com/identity/token"*)
    printf '{"access_token":"mock-iam-token"}\n200' ;;
  *"/protection-groups/777:888:999/runs"*)
    c=\$(cat "$ONHOLD_POLL_FILE")
    c=\$((c + 1))
    echo "\$c" > "$ONHOLD_POLL_FILE"
    if [[ "\$c" -eq 1 ]]; then
      printf '{"runs":[{"id":"run-onhold","localBackupInfo":{"status":"OnHold"},"objects":[{"archivalInfo":{"archivalTargetResults":[{"status":"Failed"}]}}]}]}\n200'
    else
      printf '{"runs":[{"id":"run-onhold","localBackupInfo":{"status":"SucceededWithWarning"},"objects":[{"archivalInfo":{"archivalTargetResults":[{"status":"Failed"}]}},{"archivalInfo":{"archivalTargetResults":[{"status":"Succeeded","snapshotId":"snap-onhold-005"}]}}]}]}\n200'
    fi ;;
  *)
    printf '{}\n404' ;;
esac
EOF
chmod +x "$MOCK_DIR/curl"

rc=0
export IBMCLOUD_API_KEY="test" # pragma: allowlist secret
wait_out=$(PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/wait_for_backup_run.sh" \
  "https://inst.au-syd.backup-recovery.cloud.ibm.com" "tenant1/" "public" "inst-guid" \
  "tenant1/::777:888:999" "1" "1" "/tmp" 2>/dev/null) || rc=$?
unset IBMCLOUD_API_KEY
assert_eq "wait_for_backup_run OnHold run with failed object exits 0" "0" "$rc"
assert_eq "wait_for_backup_run OnHold snapshot_id" "snap-onhold-005" "$(echo "$wait_out" | jq -r '.snapshot_id')"
assert_eq "wait_for_backup_run OnHold polled twice" "2" "$(cat "$ONHOLD_POLL_FILE")"

# 8k. AutoProtectK8s completed run prefers non-system workload namespace over system namespace
cat > "$MOCK_DIR/curl" << EOF
#!/usr/bin/env bash
url=""
for arg in "\$@"; do
  if [[ "\$arg" == http* ]]; then
    url="\$arg"
  fi
done
case "\$url" in
  *"iam.cloud.ibm.com/identity/token"*)
    printf '{"access_token":"mock-iam-token"}\n200' ;;
  *"/protection-groups/777:888:999/runs"*)
    printf '{"runs":[{"id":"run-ap-ns","status":"SucceededWithWarning","objects":[{"object":{"name":"openshift-cloud-controller-manager"},"archivalInfo":{"archivalTargetResults":[{"status":"Succeeded","snapshotId":"snap-sys-001"}]}},{"object":{"name":"ocp-rec-app-ns"},"archivalInfo":{"archivalTargetResults":[{"status":"Succeeded","snapshotId":"snap-app-002"}]}}]}]}\n200' ;;
  *)
    printf '{}\n404' ;;
esac
EOF
chmod +x "$MOCK_DIR/curl"

rc=0
export IBMCLOUD_API_KEY="test" # pragma: allowlist secret
wait_out=$(PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/wait_for_backup_run.sh" \
  "https://inst.au-syd.backup-recovery.cloud.ibm.com" "tenant1/" "public" "inst-guid" \
  "tenant1/::777:888:999" "1" "1" "/tmp" 2>/dev/null) || rc=$?
unset IBMCLOUD_API_KEY
assert_eq "wait_for_backup_run AutoProtect prefers workload namespace exits 0" "0" "$rc"
assert_eq "wait_for_backup_run AutoProtect prefers workload namespace snapshot_id" "snap-app-002" "$(echo "$wait_out" | jq -r '.snapshot_id')"

# 8k. RETRY_PREEXISTING_FAILED_RUN=true retries ONE premature t=0s failed run and waits for new run
PREFAIL_POLL_FILE="$MOCK_DIR/prefail_poll_count"
PREFAIL_POST_FILE="$MOCK_DIR/prefail_post_count"
echo "0" > "$PREFAIL_POLL_FILE"
echo "0" > "$PREFAIL_POST_FILE"
cat > "$MOCK_DIR/curl" << EOF
#!/usr/bin/env bash
url=""
method="GET"
prev=""
for arg in "\$@"; do
  if [[ "\$prev" == "-X" ]]; then
    method="\$arg"
  fi
  if [[ "\$arg" == http* ]]; then
    url="\$arg"
  fi
  prev="\$arg"
done
case "\$url" in
  *"iam.cloud.ibm.com/identity/token"*)
    printf '{"access_token":"mock-iam-token"}\n200' ;;
  *"/protection-groups/777:888:999/runs"*)
    if [[ "\$method" == "POST" ]]; then
      p=\$(cat "$PREFAIL_POST_FILE")
      echo \$((p + 1)) > "$PREFAIL_POST_FILE"
      printf '{"id":"run-retry-ok"}\n200'
    else
      c=\$(cat "$PREFAIL_POLL_FILE")
      c=\$((c + 1))
      echo "\$c" > "$PREFAIL_POLL_FILE"
      if [[ "\$c" -le 2 ]]; then
        printf '{"runs":[{"id":"run-stale-fail","localBackupInfo":{"status":"Failed"}}]}\n200'
      else
        printf '{"runs":[{"id":"run-retry-ok","localBackupInfo":{"status":"Succeeded","snapshotInfo":{"status":"Succeeded","snapshotId":"snap-retry-001"}}},{"id":"run-stale-fail","localBackupInfo":{"status":"Failed"}}]}\n200'
      fi
    fi ;;
  *)
    printf '{}\n404' ;;
esac
EOF
chmod +x "$MOCK_DIR/curl"

rc=0
export IBMCLOUD_API_KEY="test" # pragma: allowlist secret
wait_out=$(PATH="$MOCK_DIR:$PATH" RETRY_PREEXISTING_FAILED_RUN="true" "${REPO_ROOT}/scripts/wait_for_backup_run.sh" \
  "https://inst.au-syd.backup-recovery.cloud.ibm.com" "tenant1/" "public" "inst-guid" \
  "tenant1/::777:888:999" "1" "1" "/tmp" 2>/dev/null) || rc=$?
unset IBMCLOUD_API_KEY
assert_eq "wait_for_backup_run RETRY_PREEXISTING_FAILED_RUN recovers and exits 0" "0" "$rc"
assert_eq "wait_for_backup_run RETRY_PREEXISTING_FAILED_RUN triggered exactly 1 retry POST" "1" "$(cat "$PREFAIL_POST_FILE")"
assert_eq "wait_for_backup_run RETRY_PREEXISTING_FAILED_RUN returns retried snapshot_id" "snap-retry-001" "$(echo "$wait_out" | jq -r '.snapshot_id')"
assert_eq "wait_for_backup_run RETRY_PREEXISTING_FAILED_RUN returns retried run_id" "run-retry-ok" "$(echo "$wait_out" | jq -r '.run_id')"

# 8l. RETRY_PREEXISTING_FAILED_RUN=true still exits 1 when the newly triggered retry run ALSO fails
PREFAIL2_POLL_FILE="$MOCK_DIR/prefail2_poll_count"
echo "0" > "$PREFAIL2_POLL_FILE"
cat > "$MOCK_DIR/curl" << EOF
#!/usr/bin/env bash
url=""
method="GET"
prev=""
for arg in "\$@"; do
  if [[ "\$prev" == "-X" ]]; then
    method="\$arg"
  fi
  if [[ "\$arg" == http* ]]; then
    url="\$arg"
  fi
  prev="\$arg"
done
case "\$url" in
  *"iam.cloud.ibm.com/identity/token"*)
    printf '{"access_token":"mock-iam-token"}\n200' ;;
  *"/protection-groups/777:888:999/runs"*)
    if [[ "\$method" == "POST" ]]; then
      printf '{"id":"run-retry-fail"}\n200'
    else
      c=\$(cat "$PREFAIL2_POLL_FILE")
      c=\$((c + 1))
      echo "\$c" > "$PREFAIL2_POLL_FILE"
      if [[ "\$c" -eq 1 ]]; then
        printf '{"runs":[{"id":"run-stale-fail","localBackupInfo":{"status":"Failed"}}]}\n200'
      else
        printf '{"runs":[{"id":"run-retry-fail","localBackupInfo":{"status":"Failed"}}]}\n200'
      fi
    fi ;;
  *)
    printf '{}\n404' ;;
esac
EOF
chmod +x "$MOCK_DIR/curl"

rc=0
export IBMCLOUD_API_KEY="test" # pragma: allowlist secret
PATH="$MOCK_DIR:$PATH" RETRY_PREEXISTING_FAILED_RUN="true" "${REPO_ROOT}/scripts/wait_for_backup_run.sh" \
  "https://inst.au-syd.backup-recovery.cloud.ibm.com" "tenant1/" "public" "inst-guid" \
  "tenant1/::777:888:999" "1" "1" "/tmp" >/dev/null 2>&1 || rc=$?
unset IBMCLOUD_API_KEY
assert_eq "wait_for_backup_run RETRY_PREEXISTING_FAILED_RUN fails fast when retry run also fails" "1" "$rc"

# 8m. RETRY_PREEXISTING_FAILED_RUN=true still retries when Poll #1 hits HTTP 503 and retry POST hits 503 once
PREFAIL3_GET_FILE="$MOCK_DIR/prefail3_get_count"
PREFAIL3_POST_FILE="$MOCK_DIR/prefail3_post_count"
echo "0" > "$PREFAIL3_GET_FILE"
echo "0" > "$PREFAIL3_POST_FILE"
cat > "$MOCK_DIR/curl" << EOF
#!/usr/bin/env bash
url=""
method="GET"
prev=""
for arg in "\$@"; do
  if [[ "\$prev" == "-X" ]]; then
    method="\$arg"
  fi
  if [[ "\$arg" == http* ]]; then
    url="\$arg"
  fi
  prev="\$arg"
done
case "\$url" in
  *"iam.cloud.ibm.com/identity/token"*)
    printf '{"access_token":"mock-iam-token"}\n200' ;;
  *"/protection-groups/777:888:999/runs"*)
    if [[ "\$method" == "POST" ]]; then
      p=\$(cat "$PREFAIL3_POST_FILE")
      p=\$((p + 1))
      echo "\$p" > "$PREFAIL3_POST_FILE"
      if [[ "\$p" -eq 1 ]]; then
        printf '{"error":"transient"}\n503'
      else
        printf '{"id":"run-retry-ok2"}\n200'
      fi
    else
      c=\$(cat "$PREFAIL3_GET_FILE")
      c=\$((c + 1))
      echo "\$c" > "$PREFAIL3_GET_FILE"
      if [[ "\$c" -eq 1 ]]; then
        printf '{"error":"transient"}\n503'
      elif [[ "\$c" -le 3 ]]; then
        printf '{"runs":[{"id":"run-stale-fail","localBackupInfo":{"status":"Failed"}}]}\n200'
      else
        printf '{"runs":[{"id":"run-retry-ok2","objects":[{"object":{"name":"brs-backup-agent-abc"},"archivalInfo":{"archivalTargetResults":[{"status":"Succeeded","snapshotId":"snap-agent-skip"}]}},{"object":{"name":"my-app"},"archivalInfo":{"archivalTargetResults":[{"status":"Succeeded","snapshotId":"snap-retry-app"}]}}]}]}\n200'
      fi
    fi ;;
  *)
    printf '{}\n404' ;;
esac
EOF
chmod +x "$MOCK_DIR/curl"

rc=0
export IBMCLOUD_API_KEY="test" # pragma: allowlist secret
wait_out=$(PATH="$MOCK_DIR:$PATH" RETRY_PREEXISTING_FAILED_RUN="true" "${REPO_ROOT}/scripts/wait_for_backup_run.sh" \
  "https://inst.au-syd.backup-recovery.cloud.ibm.com" "tenant1/" "public" "inst-guid" \
  "tenant1/::777:888:999" "1" "1" "/tmp" 2>/dev/null) || rc=$?
unset IBMCLOUD_API_KEY
assert_eq "wait_for_backup_run RETRY_PREEXISTING_FAILED_RUN handles Poll #1 503 + POST 503" "0" "$rc"
assert_eq "wait_for_backup_run RETRY_PREEXISTING_FAILED_RUN retried POST after 503" "2" "$(cat "$PREFAIL3_POST_FILE")"
assert_eq "wait_for_backup_run skips brs-backup-agent-* namespace for workload snapshot" "snap-retry-app" "$(echo "$wait_out" | jq -r '.snapshot_id')"
rm -rf "$MOCK_DIR"

###############################################################################
# 9. wait_for_recovery_completion.sh (composite recovery ID prefix stripping)
###############################################################################
echo "--- 9. wait_for_recovery_completion.sh ---"
MOCK_DIR=$(mktemp -d)
REC_URL_FILE="$MOCK_DIR/rec_url"
cat > "$MOCK_DIR/curl" << EOF
#!/usr/bin/env bash
url=""
for arg in "\$@"; do
  if [[ "\$arg" == http* ]]; then
    url="\$arg"
  fi
done
case "\$url" in
  *"iam.cloud.ibm.com/identity/token"*)
    printf '{"access_token":"mock-iam-token"}\n200' ;;
  *"/v2/data-protect/recoveries/"*)
    echo "\$url" > "$REC_URL_FILE"
    printf '{"status":"Succeeded"}\n200' ;;
  *)
    printf '{}\n404' ;;
esac
EOF
chmod +x "$MOCK_DIR/curl"

rc=0
export IBMCLOUD_API_KEY="test" # pragma: allowlist secret
PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/wait_for_recovery_completion.sh" \
  "https://inst.au-syd.backup-recovery.cloud.ibm.com" "tenant1/" "public" "inst-guid" \
  "tenant1/::rec-12345" "1" "1" "/tmp" >/dev/null 2>&1 || rc=$?
unset IBMCLOUD_API_KEY
assert_eq "wait_for_recovery_completion composite ID exits 0" "0" "$rc"
assert_eq "wait_for_recovery_completion strips tenant prefix" \
  "https://inst.au-syd.backup-recovery.cloud.ibm.com/v2/data-protect/recoveries/rec-12345" \
  "$(cat "$REC_URL_FILE")"

# 9b. Empty recovery ID fails fast (B3)
rc=0
export IBMCLOUD_API_KEY="test" # pragma: allowlist secret
PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/wait_for_recovery_completion.sh" \
  "https://inst.au-syd.backup-recovery.cloud.ibm.com" "tenant1/" "public" "inst-guid" \
  "" "1" "1" "/tmp" >/dev/null 2>&1 || rc=$?
unset IBMCLOUD_API_KEY
assert_eq "wait_for_recovery_completion empty ID exits 1" "1" "$rc"

# 9c. SucceededWithWarning exits 0 without polling until timeout (B3)
cat > "$MOCK_DIR/curl" << EOF
#!/usr/bin/env bash
url=""
for arg in "\$@"; do
  if [[ "\$arg" == http* ]]; then
    url="\$arg"
  fi
done
case "\$url" in
  *"iam.cloud.ibm.com/identity/token"*)
    printf '{"access_token":"mock-iam-token"}\n200' ;;
  *"/v2/data-protect/recoveries/"*)
    printf '{"status":"SucceededWithWarning"}\n200' ;;
  *)
    printf '{}\n404' ;;
esac
EOF
chmod +x "$MOCK_DIR/curl"
rc=0
export IBMCLOUD_API_KEY="test" # pragma: allowlist secret
PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/wait_for_recovery_completion.sh" \
  "https://inst.au-syd.backup-recovery.cloud.ibm.com" "tenant1/" "public" "inst-guid" \
  "rec-warn" "1" "1" "/tmp" >/dev/null 2>&1 || rc=$?
unset IBMCLOUD_API_KEY
assert_eq "wait_for_recovery_completion SucceededWithWarning exits 0" "0" "$rc"

# 9d. Failed exits 1 even when ALLOW_TIMEOUT_CONTINUE=true (B3)
cat > "$MOCK_DIR/curl" << EOF
#!/usr/bin/env bash
url=""
for arg in "\$@"; do
  if [[ "\$arg" == http* ]]; then
    url="\$arg"
  fi
done
case "\$url" in
  *"iam.cloud.ibm.com/identity/token"*)
    printf '{"access_token":"mock-iam-token"}\n200' ;;
  *"/v2/data-protect/recoveries/"*)
    printf '{"status":"Failed"}\n200' ;;
  *)
    printf '{}\n404' ;;
esac
EOF
chmod +x "$MOCK_DIR/curl"
rc=0
export IBMCLOUD_API_KEY="test" # pragma: allowlist secret
ALLOW_TIMEOUT_CONTINUE="true" PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/wait_for_recovery_completion.sh" \
  "https://inst.au-syd.backup-recovery.cloud.ibm.com" "tenant1/" "public" "inst-guid" \
  "rec-fail" "1" "1" "/tmp" >/dev/null 2>&1 || rc=$?
unset IBMCLOUD_API_KEY
assert_eq "wait_for_recovery_completion Failed exits 1 with ALLOW_TIMEOUT_CONTINUE=true" "1" "$rc"

# 9e. Timeout exits 1 by default and exits 0 when ALLOW_TIMEOUT_CONTINUE=true (B3)
rc=0
export IBMCLOUD_API_KEY="test" # pragma: allowlist secret
PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/wait_for_recovery_completion.sh" \
  "https://inst.au-syd.backup-recovery.cloud.ibm.com" "tenant1/" "public" "inst-guid" \
  "rec-timeout" "0" "1" "/tmp" >/dev/null 2>&1 || rc=$?
unset IBMCLOUD_API_KEY
assert_eq "wait_for_recovery_completion timeout exits 1 by default" "1" "$rc"

rc=0
export IBMCLOUD_API_KEY="test" # pragma: allowlist secret
ALLOW_TIMEOUT_CONTINUE="true" PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/wait_for_recovery_completion.sh" \
  "https://inst.au-syd.backup-recovery.cloud.ibm.com" "tenant1/" "public" "inst-guid" \
  "rec-timeout" "0" "1" "/tmp" >/dev/null 2>&1 || rc=$?
unset IBMCLOUD_API_KEY
assert_eq "wait_for_recovery_completion timeout exits 0 with ALLOW_TIMEOUT_CONTINUE=true" "0" "$rc"

# 9f. kFailure and kCanceled exit 1 immediately even with ALLOW_TIMEOUT_CONTINUE=true
for kstatus in kFailure kCanceled; do
  cat > "$MOCK_DIR/curl" << EOF
#!/usr/bin/env bash
url=""
for arg in "\$@"; do
  if [[ "\$arg" == http* ]]; then
    url="\$arg"
  fi
done
case "\$url" in
  *"iam.cloud.ibm.com/identity/token"*)
    printf '{"access_token":"mock-iam-token"}\n200' ;;
  *"/v2/data-protect/recoveries/"*)
    printf '{"status":"${kstatus}"}\n200' ;;
  *)
    printf '{}\n404' ;;
esac
EOF
  chmod +x "$MOCK_DIR/curl"
  rc=0
  export IBMCLOUD_API_KEY="test" # pragma: allowlist secret
  ALLOW_TIMEOUT_CONTINUE="true" PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/wait_for_recovery_completion.sh" \
    "https://inst.au-syd.backup-recovery.cloud.ibm.com" "tenant1/" "public" "inst-guid" \
    "rec-${kstatus}" "1" "1" "/tmp" >/dev/null 2>&1 || rc=$?
  unset IBMCLOUD_API_KEY
  assert_eq "wait_for_recovery_completion ${kstatus} exits 1 with ALLOW_TIMEOUT_CONTINUE=true" "1" "$rc"
done

# 9g. Transient HTTP 503 is retried until Succeeded
REC_RETRY_FILE="$MOCK_DIR/rec_retry_count"
echo "0" > "$REC_RETRY_FILE"
cat > "$MOCK_DIR/curl" << EOF
#!/usr/bin/env bash
url=""
for arg in "\$@"; do
  if [[ "\$arg" == http* ]]; then
    url="\$arg"
  fi
done
case "\$url" in
  *"iam.cloud.ibm.com/identity/token"*)
    printf '{"access_token":"mock-iam-token"}\n200' ;;
  *"/v2/data-protect/recoveries/"*)
    c=\$(cat "$REC_RETRY_FILE")
    c=\$((c + 1))
    echo "\$c" > "$REC_RETRY_FILE"
    if [[ "\$c" -eq 1 ]]; then
      printf '{"error":"service unavailable"}\n503'
    else
      printf '{"status":"Succeeded"}\n200'
    fi ;;
  *)
    printf '{}\n404' ;;
esac
EOF
chmod +x "$MOCK_DIR/curl"
rc=0
export IBMCLOUD_API_KEY="test" # pragma: allowlist secret
PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/wait_for_recovery_completion.sh" \
  "https://inst.au-syd.backup-recovery.cloud.ibm.com" "tenant1/" "public" "inst-guid" \
  "rec-503" "1" "1" "/tmp" >/dev/null 2>&1 || rc=$?
unset IBMCLOUD_API_KEY
assert_eq "wait_for_recovery_completion HTTP 503 retry exits 0" "0" "$rc"
assert_eq "wait_for_recovery_completion HTTP 503 polled twice" "2" "$(cat "$REC_RETRY_FILE")"
rm -rf "$MOCK_DIR"

###############################################################################
# 10. delete_auto_protect_pg.sh (objects[].id fallback + CLI stderr isolation)
###############################################################################
echo "--- 10. delete_auto_protect_pg.sh ---"
MOCK_DIR=$(mktemp -d)
DELETED_PG_FILE="$MOCK_DIR/deleted_pg_id"
cat > "$MOCK_DIR/sleep" << 'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$MOCK_DIR/sleep"
cat > "$MOCK_DIR/ibmcloud" << EOF
#!/usr/bin/env bash
cmd="\$*"
case "\$cmd" in
  "login "*)
    exit 0 ;;
  "backup-recovery config set "*)
    exit 0 ;;
  "backup-recovery protection-source registration-get "*)
    echo "Notice: A newer version of ibmcloud CLI is available." >&2
    printf '{"id":4242,"kubernetesParams":{}}\n' ;;
  "backup-recovery protection-group list "*)
    echo "Notice: A newer version of ibmcloud CLI is available." >&2
    printf '{"protectionGroups":[{"id":"tenant1/::111:222:333","name":"AutoProtectK8s-010126-1200","isDeleted":false,"policyId":"pol-1","kubernetesParams":{"objects":[{"id":4242}]}}]}\n' ;;
  "backup-recovery protection-group get "*)
    echo "Notice: A newer version of ibmcloud CLI is available." >&2
    printf '{"id":"111:222:333","name":"AutoProtectK8s-010126-1200","policyId":"pol-1","environment":"kKubernetes","kubernetesParams":{"objects":[{"id":4242}]}}\n' ;;
  "backup-recovery protection-group update "*)
    exit 0 ;;
  "backup-recovery protection-group-run list "*)
    echo "Notice: A newer version of ibmcloud CLI is available." >&2
    printf '{"runs":[]}\n' ;;
  "backup-recovery protection-group delete "*)
    while [[ \$# -gt 0 ]]; do
      if [[ "\$1" == "--id" ]]; then
        echo "\$2" > "$DELETED_PG_FILE"
        break
      fi
      shift
    done
    exit 0 ;;
  *)
    exit 0 ;;
esac
EOF
chmod +x "$MOCK_DIR/ibmcloud"

rc=0
export IBMCLOUD_API_KEY="test" # pragma: allowlist secret
PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/delete_auto_protect_pg.sh" \
  "au-syd" "tenant1/" "" "inst.au-syd.backup-recovery.cloud.ibm.com" "4242" "pol-1" >/dev/null 2>&1 || rc=$?
unset IBMCLOUD_API_KEY
assert_eq "delete_auto_protect_pg objects[].id fallback + stderr noise exits 0" "0" "$rc"
assert_eq "delete_auto_protect_pg discovered and deleted expected PG ID" "111:222:333" "$(cat "$DELETED_PG_FILE" 2>/dev/null || echo '')"

# 10b. Transient 503 error on protection-group get does NOT skip pg_delete
rm -f "$DELETED_PG_FILE"
cat > "$MOCK_DIR/ibmcloud" << EOF
#!/usr/bin/env bash
cmd="\$*"
case "\$cmd" in
  "login "*) exit 0 ;;
  "backup-recovery config set "*) exit 0 ;;
  "backup-recovery protection-group get "*)
    echo "FAILED: 503 Service Unavailable (trace 1753404518)" >&2
    exit 1 ;;
  "backup-recovery protection-group-run list "*)
    printf '{"runs":[]}\n' ;;
  "backup-recovery protection-group delete "*)
    while [[ \$# -gt 0 ]]; do
      if [[ "\$1" == "--id" ]]; then
        echo "\$2" > "$DELETED_PG_FILE"
        break
      fi
      shift
    done
    exit 0 ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$MOCK_DIR/ibmcloud"

rc=0
export IBMCLOUD_API_KEY="test" # pragma: allowlist secret
PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/delete_auto_protect_pg.sh" \
  "au-syd" "tenant1/" "tenant1/::111:222:333" "inst.au-syd.backup-recovery.cloud.ibm.com" >/dev/null 2>&1 || rc=$?
unset IBMCLOUD_API_KEY
assert_eq "delete_auto_protect_pg transient pg_pause error exits 0" "0" "$rc"
assert_eq "delete_auto_protect_pg still deletes PG after transient pg_pause error" "111:222:333" "$(cat "$DELETED_PG_FILE" 2>/dev/null || echo '')"
rm -rf "$MOCK_DIR"

###############################################################################
# 11. scripts/wait-for-source-discovery.sh & scripts/wait-for-deregistration.sh
###############################################################################
echo "=== Testing wait-for-source-discovery.sh & wait-for-deregistration.sh ==="

MOCK_DIR=$(make_mock_env)
HOME_LOG="${MOCK_DIR}/ibmcloud_home.log"
cat > "$MOCK_DIR/ibmcloud" << EOF
#!/usr/bin/env bash
echo "\${IBMCLOUD_HOME:-}" >> "${HOME_LOG}"
cmd="\$*"
case "\$cmd" in
  "login "*) exit 0 ;;
  "backup-recovery config set "*) exit 0 ;;
  "backup-recovery protection-source registration-get "*)
    echo "WARNING: Plugin update available" >&2
    printf '{"authenticationStatus":"Finished"}\n' ;;
  "backup-recovery protection-source list "*)
    echo "WARNING: Notice on stderr" >&2
    printf '{"protectionSources":[{"nodes":[{"id":1}]}]}\n' ;;
  "backup-recovery protection-source registrations-list "*)
    echo "WARNING: Notice on stderr" >&2
    printf '{"registrations":[]}\n' ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$MOCK_DIR/ibmcloud"

rc=0
export IBMCLOUD_API_KEY="test" # pragma: allowlist secret
PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/wait-for-source-discovery.sh" \
  "us-south" "tenant1/" "42" "inst.private.us-south.backup-recovery.cloud.ibm.com" 10 1 >/dev/null 2>&1 || rc=$?
assert_eq "wait-for-source-discovery ignores CLI stderr noise and exits 0" "0" "$rc"
DISC_HOME=$(head -n1 "$HOME_LOG" 2>/dev/null || echo "")
if [[ -n "$DISC_HOME" && "$DISC_HOME" != "${HOME}" ]]; then
  pass "wait-for-source-discovery uses isolated IBMCLOUD_HOME"
else
  fail "wait-for-source-discovery did not isolate IBMCLOUD_HOME (got: '${DISC_HOME}')"
fi

: > "$HOME_LOG"
rc=0
PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/wait-for-deregistration.sh" \
  "us-south" "tenant1/" "inst.private.us-south.backup-recovery.cloud.ibm.com" "conn-1" "https://cluster.example" 10 1 >/dev/null 2>&1 || rc=$?
unset IBMCLOUD_API_KEY
assert_eq "wait-for-deregistration ignores CLI stderr noise and exits 0" "0" "$rc"
DEREG_HOME=$(head -n1 "$HOME_LOG" 2>/dev/null || echo "")
if [[ -n "$DEREG_HOME" && "$DEREG_HOME" != "${HOME}" ]]; then
  pass "wait-for-deregistration uses isolated IBMCLOUD_HOME"
else
  fail "wait-for-deregistration did not isolate IBMCLOUD_HOME (got: '${DEREG_HOME}')"
fi
rm -rf "$MOCK_DIR"

###############################################################################
# 12. scripts/trigger_backup_run.sh (portable loops & kSuccess/kWarning/kFailure)
###############################################################################
echo "=== Testing scripts/trigger_backup_run.sh ==="

MOCK_DIR=$(make_mock_env)
POST_MARKER="${MOCK_DIR}/post_called"

# 12a. Empty runs[] -> triggers POST cleanly with zero bogus Run[0]/Run[-1] iterations
cat > "$MOCK_DIR/curl" << EOF
#!/usr/bin/env bash
args="\$*"
if [[ "\$args" == *"/identity/token"* ]]; then
  printf '{"access_token":"tok-1"}\n'
elif [[ "\$args" == *"-X GET"* ]]; then
  printf '{"runs":[]}\n200\n'
elif [[ "\$args" == *"-X POST"* ]]; then
  touch "${POST_MARKER}"
  printf '{"id":"run-1"}\n200\n'
fi
EOF
chmod +x "$MOCK_DIR/curl"

rc=0
export IBMCLOUD_API_KEY="test" # pragma: allowlist secret
TRIG_OUT=$(PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/trigger_backup_run.sh" \
  "https://inst.us-south.backup-recovery.cloud.ibm.com" "tenant1/" "public" "inst-1" "tenant1/::1:2:3" 2>&1) || rc=$?
assert_eq "trigger_backup_run empty runs[] exits 0" "0" "$rc"
if [[ -f "$POST_MARKER" ]] && ! grep -q "Run\[0\]" <<< "$TRIG_OUT" && ! grep -q "Run\[-1\]" <<< "$TRIG_OUT"; then
  pass "trigger_backup_run empty runs[] triggers POST without bogus seq iterations"
else
  fail "trigger_backup_run empty runs[] failed or ran bogus iterations: ${TRIG_OUT}"
fi

# 12b. Terminal kSuccess / kWarning / kFailure statuses are NOT treated as active
for term_status in kSuccess kWarning kFailure; do
  rm -f "$POST_MARKER"
  cat > "$MOCK_DIR/curl" << EOF
#!/usr/bin/env bash
args="\$*"
if [[ "\$args" == *"/identity/token"* ]]; then
  printf '{"access_token":"tok-1"}\n'
elif [[ "\$args" == *"-X GET"* ]]; then
  printf '{"runs":[{"status":"${term_status}","archivalInfo":{"archivalTargetResults":[]}}]}\n200\n'
elif [[ "\$args" == *"-X POST"* ]]; then
  touch "${POST_MARKER}"
  printf '{"id":"run-2"}\n200\n'
fi
EOF
  chmod +x "$MOCK_DIR/curl"
  rc=0
  PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/trigger_backup_run.sh" \
    "https://inst.us-south.backup-recovery.cloud.ibm.com" "tenant1/" "public" "inst-1" "tenant1/::1:2:3" >/dev/null 2>&1 || rc=$?
  if [[ "$rc" -eq 0 && -f "$POST_MARKER" ]]; then
    pass "trigger_backup_run treats ${term_status} as terminal and triggers POST"
  else
    fail "trigger_backup_run falsely treated ${term_status} as active (rc=${rc})"
  fi
done

# 12c. Active kRunning status skips POST
rm -f "$POST_MARKER"
cat > "$MOCK_DIR/curl" << EOF
#!/usr/bin/env bash
args="\$*"
if [[ "\$args" == *"/identity/token"* ]]; then
  printf '{"access_token":"tok-1"}\n'
elif [[ "\$args" == *"-X GET"* ]]; then
  printf '{"runs":[{"status":"kRunning","archivalInfo":{"archivalTargetResults":[]}}]}\n200\n'
elif [[ "\$args" == *"-X POST"* ]]; then
  touch "${POST_MARKER}"
  printf '{"id":"run-3"}\n200\n'
fi
EOF
chmod +x "$MOCK_DIR/curl"
rc=0
PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/trigger_backup_run.sh" \
  "https://inst.us-south.backup-recovery.cloud.ibm.com" "tenant1/" "public" "inst-1" "tenant1/::1:2:3" >/dev/null 2>&1 || rc=$?
unset IBMCLOUD_API_KEY
if [[ "$rc" -eq 0 && ! -f "$POST_MARKER" ]]; then
  pass "trigger_backup_run skips POST when kRunning run is active"
else
  fail "trigger_backup_run should have skipped POST on kRunning (rc=${rc})"
fi
rm -rf "$MOCK_DIR"

###############################################################################
# 13. patch-datamover-tolerations.sh missing DaemonSet fails closed
###############################################################################
echo "=== Testing patch-datamover-tolerations missing DaemonSet ==="
MOCK_DIR=$(make_mock_env)
cat > "$MOCK_DIR/kubectl" << 'EOF'
#!/usr/bin/env bash
echo ""
EOF
chmod +x "$MOCK_DIR/kubectl"
rc=0
PATH="$MOCK_DIR:$PATH" BINARIES_PATH="$MOCK_DIR" DATAMOVER_WAIT_ATTEMPTS=1 DATAMOVER_WAIT_INTERVAL=0 \
  TOLERATIONS_JSON='[{"operator":"Exists"}]' \
  "${REPO_ROOT}/scripts/patch-datamover-tolerations.sh" >/dev/null 2>&1 || rc=$?
assert_eq "patch-datamover-tolerations exits 1 when cohesity-dm not found" "1" "$rc"

# 13b. kubectl error during polling is surfaced in stderr instead of swallowed
cat > "$MOCK_DIR/kubectl" << 'EOF'
#!/usr/bin/env bash
echo "Unauthorized" >&2
exit 1
EOF
chmod +x "$MOCK_DIR/kubectl"
rc=0
ERR_OUT=$(PATH="$MOCK_DIR:$PATH" BINARIES_PATH="$MOCK_DIR" DATAMOVER_WAIT_ATTEMPTS=1 DATAMOVER_WAIT_INTERVAL=0 \
  TOLERATIONS_JSON='[{"operator":"Exists"}]' \
  "${REPO_ROOT}/scripts/patch-datamover-tolerations.sh" 2>&1) || rc=$?
assert_eq "patch-datamover-tolerations exits 1 on kubectl auth error" "1" "$rc"
if grep -q "Last kubectl error: Unauthorized" <<< "$ERR_OUT"; then
  pass "patch-datamover-tolerations surfaces kubectl stderr on failure"
else
  fail "patch-datamover-tolerations hid kubectl stderr: ${ERR_OUT}"
fi
rm -rf "$MOCK_DIR"

###############################################################################
# 14. HTTP 401 token refresh in wait_for_backup_run.sh & wait_for_recovery_completion.sh
###############################################################################
echo "=== Testing HTTP 401 token refresh in polling scripts ==="
MOCK_DIR=$(make_mock_env)
CALL_COUNT_FILE="${MOCK_DIR}/calls"
echo "0" > "$CALL_COUNT_FILE"
cat > "$MOCK_DIR/curl" << EOF
#!/usr/bin/env bash
args="\$*"
if [[ "\$args" == *"/identity/token"* ]]; then
  printf '{"access_token":"tok-refreshed"}\n'
  exit 0
fi
c=\$(cat "${CALL_COUNT_FILE}")
c=\$((c + 1))
echo "\$c" > "${CALL_COUNT_FILE}"
if [[ "\$c" -eq 1 ]]; then
  printf '{"error":"unauthorized"}\n401\n'
else
  printf '{"runs":[{"id":"r401","objects":[{"archivalInfo":{"archivalTargetResults":[{"status":"Succeeded","snapshotId":"snap-401"}]}}]}]}\n200\n'
fi
EOF
chmod +x "$MOCK_DIR/curl"
rc=0
export IBMCLOUD_API_KEY="test" # pragma: allowlist secret
OUT_401=$(PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/wait_for_backup_run.sh" \
  "https://inst.us-south.backup-recovery.cloud.ibm.com" "tenant/" "public" "inst-1" "tenant/::1:2:3" 1 1 "$MOCK_DIR" 2>/dev/null) || rc=$?
assert_eq "wait_for_backup_run recovers from HTTP 401 via token refresh" "0" "$rc"
assert_eq "wait_for_backup_run 401 refresh returns snapshot_id" "snap-401" "$(jq -r '.snapshot_id' <<< "$OUT_401")"

echo "0" > "$CALL_COUNT_FILE"
cat > "$MOCK_DIR/curl" << EOF
#!/usr/bin/env bash
args="\$*"
if [[ "\$args" == *"/identity/token"* ]]; then
  printf '{"access_token":"tok-refreshed"}\n'
  exit 0
fi
c=\$(cat "${CALL_COUNT_FILE}")
c=\$((c + 1))
echo "\$c" > "${CALL_COUNT_FILE}"
if [[ "\$c" -eq 1 ]]; then
  printf '{"error":"unauthorized"}\n401\n'
else
  printf '{"id":"rec-401","status":"Succeeded"}\n200\n'
fi
EOF
chmod +x "$MOCK_DIR/curl"
rc=0
PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/wait_for_recovery_completion.sh" \
  "https://inst.us-south.backup-recovery.cloud.ibm.com" "tenant/" "public" "inst-1" "rec-401" 1 1 "$MOCK_DIR" >/dev/null 2>&1 || rc=$?
unset IBMCLOUD_API_KEY
assert_eq "wait_for_recovery_completion recovers from HTTP 401 via token refresh" "0" "$rc"
rm -rf "$MOCK_DIR"

###############################################################################
# 15. scripts/dsc-helm-diagnostics.sh
###############################################################################
echo "=== Testing scripts/dsc-helm-diagnostics.sh ==="
MOCK_DIR=$(make_mock_env)
cat > "$MOCK_DIR/kubectl" << 'EOF'
#!/usr/bin/env bash
case "$*" in
  *"get pvc"*"-o name"*) echo "persistentvolumeclaim/primary-vol-dsc-0" ;;
  *"get pods"*"--field-selector=status.phase=Running"*) echo "pod/dsc-0" ;;
  *"get storageclass my-sc"*) exit 0 ;;
  *) echo "ok" ;;
esac
EOF
chmod +x "$MOCK_DIR/kubectl"
DIAG_OK=$(PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/dsc-helm-diagnostics.sh" ibm-brs-data-source-connector my-sc 2>&1)
if grep -q "StorageClass 'my-sc': EXISTS" <<< "$DIAG_OK" && ! grep -q "orphaned from a previous failed install" <<< "$DIAG_OK"; then
  pass "dsc-helm-diagnostics healthy install avoids misleading orphaned-PVC warning"
else
  fail "dsc-helm-diagnostics healthy install unexpected output: ${DIAG_OK}"
fi

cat > "$MOCK_DIR/kubectl" << 'EOF'
#!/usr/bin/env bash
case "$*" in
  *"get pvc"*"-o name"*) echo "persistentvolumeclaim/primary-vol-dsc-0" ;;
  *"get pods"*"--field-selector=status.phase=Running"*) echo "" ;;
  *"get storageclass missing-sc"*) exit 1 ;;
  *) echo "ok" ;;
esac
EOF
chmod +x "$MOCK_DIR/kubectl"
DIAG_BAD=$(PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/dsc-helm-diagnostics.sh" ibm-brs-data-source-connector missing-sc 2>&1)
if grep -q "orphaned from a previous failed install" <<< "$DIAG_BAD" && grep -q "StorageClass 'missing-sc': NOT FOUND" <<< "$DIAG_BAD"; then
  pass "dsc-helm-diagnostics warns on orphaned PVC with no Running pod and missing SC"
else
  fail "dsc-helm-diagnostics orphaned state unexpected output: ${DIAG_BAD}"
fi
rm -rf "$MOCK_DIR"

###############################################################################
# 16. scripts/ensure_vpe.sh
###############################################################################
echo "=== Testing scripts/ensure_vpe.sh ==="
MOCK_DIR=$(make_mock_env)
CLI_LOG="${MOCK_DIR}/ibmcloud.log"
cat > "$MOCK_DIR/ibmcloud" << EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "${CLI_LOG}"
case "\$*" in
  "login "*) exit 0 ;;
  "is endpoint-gateways "*) printf '[{"id":"vpe-existing","name":"my-vpe","vpc":{"id":"vpc-1"}}]\n' ;;
  "is subnet-reserved-ips sub-1"*) printf '[{"id":"rip-existing-1","target":{"id":"vpe-existing"}}]\n' ;;
  "is subnet-reserved-ips sub-2"*) printf '[{"id":"rip-existing-2","target":{"id":"vpe-existing"}}]\n' ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$MOCK_DIR/ibmcloud"
export IBMCLOUD_API_KEY="test" # pragma: allowlist secret
VPE_OUT=$(PATH="$MOCK_DIR:$PATH" PROVIDER_VISIBILITY="private" "${REPO_ROOT}/scripts/ensure_vpe.sh" my-vpe vpc-1 crn:brs rg-1 us-south sg-1 "sub-1,sub-2" 2>/dev/null)
assert_eq "ensure_vpe idempotent existing VPE returns existing ID" "vpe-existing" "$VPE_OUT"
if ! grep -q -- "--apikey" "$CLI_LOG"; then
  pass "ensure_vpe does not pass --apikey on ibmcloud login argv"
else
  fail "ensure_vpe passed --apikey on argv"
fi
if grep -q -- "-a private.cloud.ibm.com" "$CLI_LOG"; then
  pass "ensure_vpe passes private API endpoint when PROVIDER_VISIBILITY=private"
else
  fail "ensure_vpe did not pass -a private.cloud.ibm.com: $(cat "$CLI_LOG")"
fi
if ! grep -q "subnet-reserved-ip-create" "$CLI_LOG"; then
  pass "ensure_vpe skips reserved-ip create when all subnets already bound"
else
  fail "ensure_vpe unexpectedly created reserved IP: $(cat "$CLI_LOG")"
fi

# Existing VPE with missing subnet sub-2 -> reconciles ONLY sub-2
: > "$CLI_LOG"
cat > "$MOCK_DIR/ibmcloud" << EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "${CLI_LOG}"
case "\$*" in
  "login "*) exit 0 ;;
  "is endpoint-gateways "*) printf '[{"id":"vpe-existing","name":"my-vpe","vpc":{"id":"vpc-1"}}]\n' ;;
  "is subnet-reserved-ips sub-1"*) printf '[{"id":"rip-existing-1","target":{"id":"vpe-existing"}}]\n' ;;
  "is subnet-reserved-ips sub-2"*) printf '[]\n' ;;
  "is subnet-reserved-ip-create sub-2"*) printf '{"id":"rip-reconciled-2"}\n' ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$MOCK_DIR/ibmcloud"
VPE_REC=$(PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/ensure_vpe.sh" my-vpe vpc-1 crn:brs rg-1 us-south sg-1 "sub-1,sub-2" 2>/dev/null)
if grep -q "rip-reconciled-2" <<< "$VPE_REC" && grep -q "vpe-existing" <<< "$VPE_REC" \
  && grep -q "subnet-reserved-ip-create sub-2" "$CLI_LOG" \
  && ! grep -q "subnet-reserved-ip-create sub-1" "$CLI_LOG"; then
  pass "ensure_vpe reconciles only missing subnet reserved IPs on existing VPE"
else
  fail "ensure_vpe reconcile path unexpected: out='${VPE_REC}' log='$(cat "$CLI_LOG")'"
fi

: > "$CLI_LOG"
cat > "$MOCK_DIR/ibmcloud" << EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "${CLI_LOG}"
case "\$*" in
  "login "*) exit 0 ;;
  "is endpoint-gateways "*) printf '[]\n' ;;
  "is endpoint-gateway-create "*) printf '{"id":"vpe-new"}\n' ;;
  "is subnet-reserved-ip-create sub-1"*) printf '{"id":"rip-1"}\n' ;;
  "is subnet-reserved-ip-create sub-2"*) printf '{"id":"rip-2"}\n' ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$MOCK_DIR/ibmcloud"
VPE_NEW=$(PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/ensure_vpe.sh" my-vpe vpc-1 crn:brs rg-1 us-south sg-1 "sub-1,sub-2" 2>/dev/null)
if grep -q "rip-1" <<< "$VPE_NEW" && grep -q "rip-2" <<< "$VPE_NEW" && grep -q "vpe-new" <<< "$VPE_NEW" \
  && grep -q -- "--target vpe-new --trt endpoint_gateway --auto-delete true" "$CLI_LOG" \
  && ! grep -q "endpoint-gateway-reserved-ip-bind" "$CLI_LOG"; then
  pass "ensure_vpe creates VPE and atomic bound --auto-delete true reserved IPs"
else
  fail "ensure_vpe create path unexpected output/calls: out='${VPE_NEW}' log='$(cat "$CLI_LOG")'"
fi

# Non-US region with PROVIDER_VISIBILITY=private logs in via us-south private accounts endpoint then targets jp-tok
: > "$CLI_LOG"
cat > "$MOCK_DIR/ibmcloud" << EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "${CLI_LOG}"
case "\$*" in
  "login "*) exit 0 ;;
  "target "*) exit 0 ;;
  "is endpoint-gateways "*) printf '[{"id":"vpe-existing","name":"my-vpe","vpc":{"id":"vpc-1"}}]\n' ;;
  "is subnet-reserved-ips "*) printf '[{"id":"rip-1","target":{"id":"vpe-existing"}}]\n' ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$MOCK_DIR/ibmcloud"
VPE_JP=$(PATH="$MOCK_DIR:$PATH" PROVIDER_VISIBILITY="private" "${REPO_ROOT}/scripts/ensure_vpe.sh" my-vpe vpc-1 crn:brs rg-1 jp-tok sg-1 "sub-1" 2>/dev/null)
if [[ "$VPE_JP" == "vpe-existing" ]] \
  && grep -q -- "login -a private.cloud.ibm.com -r us-south -q -g rg-1" "$CLI_LOG" \
  && grep -q -- "target -r jp-tok -q" "$CLI_LOG"; then
  pass "ensure_vpe non-US private login uses us-south accounts endpoint then targets jp-tok"
else
  fail "ensure_vpe non-US private login unexpected: out='${VPE_JP}' log='$(cat "$CLI_LOG")'"
fi

# Non-US region where private login/target fails falls back cleanly to default public login
: > "$CLI_LOG"
cat > "$MOCK_DIR/ibmcloud" << EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "${CLI_LOG}"
case "\$*" in
  "login -a private.cloud.ibm.com"*) echo "no such host" >&2; exit 1 ;;
  "login -r jp-tok"*) exit 0 ;;
  "is endpoint-gateways "*) printf '[{"id":"vpe-existing","name":"my-vpe","vpc":{"id":"vpc-1"}}]\n' ;;
  "is subnet-reserved-ips "*) printf '[{"id":"rip-1","target":{"id":"vpe-existing"}}]\n' ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$MOCK_DIR/ibmcloud"
VPE_FB=$(PATH="$MOCK_DIR:$PATH" PROVIDER_VISIBILITY="private" "${REPO_ROOT}/scripts/ensure_vpe.sh" my-vpe vpc-1 crn:brs rg-1 jp-tok sg-1 "sub-1" 2>/dev/null)
unset IBMCLOUD_API_KEY
if [[ "$VPE_FB" == "vpe-existing" ]] \
  && grep -q -- "login -a private.cloud.ibm.com -r us-south" "$CLI_LOG" \
  && grep -q -- "^login -r jp-tok -q -g rg-1$" "$CLI_LOG"; then
  pass "ensure_vpe falls back to public login when private login fails"
else
  fail "ensure_vpe private fallback unexpected: out='${VPE_FB}' log='$(cat "$CLI_LOG")'"
fi
rm -rf "$MOCK_DIR"

###############################################################################
# 17. scripts/install-binaries.sh
###############################################################################
echo "=== Testing scripts/install-binaries.sh ==="
MOCK_DIR=$(make_mock_env)
INSTALL_LOG="${MOCK_DIR}/installs.log"
STUB_TAR="${MOCK_DIR}/stub.tar.gz"
STUB_SRC="${MOCK_DIR}/src"
mkdir -p "${STUB_SRC}/common-bash-library-v0.5.2/common" "${STUB_SRC}/common-bash-library-v0.5.2/ibmcloud"
cat > "${STUB_SRC}/common-bash-library-v0.5.2/common/common.sh" << EOF
install_jq() { echo "jq:\$2" >> "${INSTALL_LOG}"; }
install_kubectl() { echo "kubectl:\$2" >> "${INSTALL_LOG}"; }
EOF
cat > "${STUB_SRC}/common-bash-library-v0.5.2/ibmcloud/cli.sh" << EOF
install_ibmcloud() { echo "ibmcloud:\$2" >> "${INSTALL_LOG}"; }
install_ibmcloud_plugins() { echo "plugin:\$1:\$2" >> "${INSTALL_LOG}"; }
EOF
tar -czf "${STUB_TAR}" -C "${STUB_SRC}" common-bash-library-v0.5.2
cat > "$MOCK_DIR/curl" << EOF
#!/usr/bin/env bash
out=""
while [[ \$# -gt 0 ]]; do
  if [[ "\$1" == "--output" ]]; then out="\$2"; shift 2; continue; fi
  shift
done
cp "${STUB_TAR}" "\$out"
EOF
chmod +x "$MOCK_DIR/curl"
# Mock ibmcloud reporting no plugins so fast-exit does NOT trigger in 17a
cat > "$MOCK_DIR/ibmcloud" << 'EOF'
#!/usr/bin/env bash
printf '[]\n'
EOF
chmod +x "$MOCK_DIR/ibmcloud"
TARGET_BIN_DIR="${MOCK_DIR}/bin"
mkdir -p "${TARGET_BIN_DIR}"
rc=0
PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/install-binaries.sh" "${TARGET_BIN_DIR}" >/dev/null 2>&1 || rc=$?
assert_eq "install-binaries exits 0 with mocked archive" "0" "$rc"
if grep -q "jq:${TARGET_BIN_DIR}" "$INSTALL_LOG" && grep -q "kubectl:${TARGET_BIN_DIR}" "$INSTALL_LOG" \
  && grep -q "ibmcloud:${TARGET_BIN_DIR}" "$INSTALL_LOG" && grep -q "plugin:br:${TARGET_BIN_DIR}" "$INSTALL_LOG" \
  && grep -q "plugin:ks:${TARGET_BIN_DIR}" "$INSTALL_LOG"; then
  pass "install-binaries installs jq, kubectl, ibmcloud, br, and ks plugins"
else
  fail "install-binaries missing expected installs: $(cat "$INSTALL_LOG")"
fi

# 17b. Air-gapped fast-exit when jq/kubectl/ibmcloud + br/ks plugins already exist
cat > "$MOCK_DIR/jq" << 'EOF'
#!/usr/bin/env bash
exec /usr/bin/env PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin" jq "$@"
EOF
cat > "$MOCK_DIR/kubectl" << 'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat > "$MOCK_DIR/ibmcloud" << 'EOF'
#!/usr/bin/env bash
printf '[{"Name":"backup-recovery"},{"Name":"container-service"}]\n'
EOF
cat > "$MOCK_DIR/curl" << 'EOF'
#!/usr/bin/env bash
echo "ERROR: curl must not be called in air-gapped fast-exit" >&2
exit 99
EOF
chmod +x "$MOCK_DIR/jq" "$MOCK_DIR/kubectl" "$MOCK_DIR/ibmcloud" "$MOCK_DIR/curl"
rc=0
AIRGAP_OUT=$(PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/install-binaries.sh" "${TARGET_BIN_DIR}" 2>&1) || rc=$?
assert_eq "install-binaries air-gapped fast-exit exits 0 without curling GitHub" "0" "$rc"
if grep -q "already installed" <<< "$AIRGAP_OUT"; then
  pass "install-binaries reports fast-exit when binaries and plugins exist"
else
  fail "install-binaries missing fast-exit message: ${AIRGAP_OUT}"
fi
rm -rf "$MOCK_DIR"

###############################################################################
# 18. scripts/trigger_cross_cluster_recovery.sh
###############################################################################
echo "=== Testing scripts/trigger_cross_cluster_recovery.sh ==="
MOCK_DIR=$(make_mock_env)
XC_PAYLOAD="${MOCK_DIR}/payload.json"
cat > "$MOCK_DIR/curl" << EOF
#!/usr/bin/env bash
args="\$*"
if [[ "\$args" == *"/identity/token"* ]]; then
  printf '{"access_token":"tok-xc"}\n'
  exit 0
fi
prev=""
for arg in "\$@"; do
  if [[ "\$prev" == "-d" ]]; then
    printf '%s' "\$arg" > "${XC_PAYLOAD}"
  fi
  prev="\$arg"
done
printf '{"id":"xc-rec-1"}\n200\n'
EOF
chmod +x "$MOCK_DIR/curl"
export IBMCLOUD_API_KEY="test" # pragma: allowlist secret
rc=0
PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/trigger_cross_cluster_recovery.sh" \
  "https://inst.us-south.backup-recovery.cloud.ibm.com" "tenant/" "public" "inst-xc" \
  "tenant/::pg-42" "not-a-number" "snap-1" "rec-bad" >/dev/null 2>&1 || rc=$?
assert_eq "trigger_cross_cluster_recovery rejects non-numeric TARGET_SOURCE_ID" "1" "$rc"

rc=0
PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/trigger_cross_cluster_recovery.sh" \
  "https://inst.us-south.backup-recovery.cloud.ibm.com" "tenant/" "public" "inst-xc" \
  "tenant/::pg-42" "55555" "snap-99" 'rec-"quoted"' "restored-" "$MOCK_DIR" >/dev/null 2>&1 || rc=$?
unset IBMCLOUD_API_KEY
assert_eq "trigger_cross_cluster_recovery valid call exits 0" "0" "$rc"
assert_eq "trigger_cross_cluster_recovery safely escapes recovery name" 'rec-"quoted"' "$(jq -r '.name' "$XC_PAYLOAD")"
assert_eq "trigger_cross_cluster_recovery strips tenant:: prefix from PG ID" "pg-42" \
  "$(jq -r '.kubernetesParams.objects[0].protectionGroupId' "$XC_PAYLOAD")"
assert_eq "trigger_cross_cluster_recovery sets numeric target source ID" "55555" \
  "$(jq -r '.kubernetesParams.recoverNamespaceParams.kubernetesTargetParams.recoveryTargetConfig.newSourceConfig.source.id' "$XC_PAYLOAD")"
if [[ ! -f /tmp/recovery_id_inst-xc.txt ]]; then
  pass "trigger_cross_cluster_recovery does not write unused /tmp/recovery_id_*.txt"
else
  fail "trigger_cross_cluster_recovery wrote /tmp/recovery_id_inst-xc.txt"
fi
rm -rf "$MOCK_DIR"

###############################################################################
# 19. scripts/wait_for_namespace_cleanup.sh (including A9 kubeconfig refresh)
###############################################################################
echo "=== Testing scripts/wait_for_namespace_cleanup.sh ==="
MOCK_DIR=$(make_mock_env)
DUMMY_KC="${MOCK_DIR}/kc.yml"
echo "apiVersion: v1" > "${DUMMY_KC}"
cat > "$MOCK_DIR/kubectl" << 'EOF'
#!/usr/bin/env bash
case "$*" in
  *"get namespaces"*) exit 0 ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$MOCK_DIR/kubectl"
rc=0
CLEAN_OUT=$(PATH="$MOCK_DIR:$PATH" KUBECONFIG="${DUMMY_KC}" "${REPO_ROOT}/scripts/wait_for_namespace_cleanup.sh" ibm-brs-data-source-connector 2 "$MOCK_DIR" 2>&1) || rc=$?
assert_eq "wait_for_namespace_cleanup clean cluster exits 0" "0" "$rc"
if grep -q "All BRS-managed resources cleaned up." <<< "$CLEAN_OUT"; then
  pass "wait_for_namespace_cleanup clean cluster confirms cleanup"
else
  fail "wait_for_namespace_cleanup clean cluster did not confirm cleanup: ${CLEAN_OUT}"
fi

# Missing KUBECONFIG with no fallback -> logs manual_cleanup_notice and exits 0
MISS_OUT=$(PATH="$MOCK_DIR:$PATH" KUBECONFIG="/nonexistent/kc.yml" "${REPO_ROOT}/scripts/wait_for_namespace_cleanup.sh" ibm-brs-data-source-connector 1 "$MOCK_DIR" 2>&1)
if grep -q "could not confirm that BRS removed its agent namespace" <<< "$MISS_OUT"; then
  pass "wait_for_namespace_cleanup reports manual_cleanup_notice when KUBECONFIG missing"
else
  fail "wait_for_namespace_cleanup missing manual_cleanup_notice: ${MISS_OUT}"
fi

# Missing KUBECONFIG with A9 ibmcloud ks fallback -> refreshes kubeconfig and succeeds
cat > "$MOCK_DIR/ibmcloud" << 'EOF'
#!/usr/bin/env bash
case "$*" in
  "login "*) exit 0 ;;
  "ks cluster config "*) printf 'apiVersion: v1\nkind: Config\n' > "${KUBECONFIG}"; exit 0 ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$MOCK_DIR/ibmcloud"
export IBMCLOUD_API_KEY="test" # pragma: allowlist secret
A9_OUT=$(PATH="$MOCK_DIR:$PATH" KUBECONFIG="/nonexistent/kc.yml" CLUSTER_ID="cls-1" CLUSTER_REGION="us-south" \
  "${REPO_ROOT}/scripts/wait_for_namespace_cleanup.sh" ibm-brs-data-source-connector 1 "$MOCK_DIR" 2>&1)
unset IBMCLOUD_API_KEY
if grep -q "All BRS-managed resources cleaned up." <<< "$A9_OUT"; then
  pass "wait_for_namespace_cleanup refreshes missing kubeconfig via A9 ibmcloud ks fallback"
else
  fail "wait_for_namespace_cleanup A9 fallback failed: ${A9_OUT}"
fi
rm -rf "$MOCK_DIR"

###############################################################################
# 20. cancel_pg_runs 404 short-circuit & wait_for_backup_run HTTP 500 / 400 retry
###############################################################################
echo "=== Testing cancel_pg_runs 404 short-circuit & wait_for_backup_run 500/400 handling ==="
MOCK_DIR=$(make_mock_env)
SLEEP_LOG="${MOCK_DIR}/sleep.log"
cat > "$MOCK_DIR/sleep" << EOF
#!/usr/bin/env bash
echo "\$*" >> "${SLEEP_LOG}"
exit 0
EOF
chmod +x "$MOCK_DIR/sleep"
cat > "$MOCK_DIR/ibmcloud" << 'EOF'
#!/usr/bin/env bash
case "$*" in
  "login "*|"backup-recovery config set"*) exit 0 ;;
  "backup-recovery protection-group get"*) echo "HTTP 404: protection group not found" >&2; exit 1 ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$MOCK_DIR/ibmcloud"
export IBMCLOUD_API_KEY="test" # pragma: allowlist secret
rc=0
C404_OUT=$(PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/cancel_pg_runs.sh" us-south tenant/ "tenant/::pg-404" "https://inst.us-south.backup-recovery.cloud.ibm.com" 2>&1) || rc=$?
unset IBMCLOUD_API_KEY
assert_eq "cancel_pg_runs 404 short-circuit exits 0" "0" "$rc"
if grep -q "already deleted" <<< "$C404_OUT" && [[ ! -s "$SLEEP_LOG" ]]; then
  pass "cancel_pg_runs 404 short-circuit exits without settle sleeps"
else
  fail "cancel_pg_runs 404 did not short-circuit cleanly: out='${C404_OUT}' sleeps='$(cat "$SLEEP_LOG" 2>/dev/null || true)'"
fi

# Transient 503 whose IDs contain "404" must NOT false-match as HTTP 404
: > "$SLEEP_LOG"
cat > "$MOCK_DIR/ibmcloud" << 'EOF'
#!/usr/bin/env bash
case "$*" in
  "login "*|"backup-recovery config set"*) exit 0 ;;
  "backup-recovery protection-group get"*) echo "HTTP 503: transient failure for pg-240404 req-a404f2" >&2; exit 1 ;;
  "backup-recovery protection-group-run list"*) printf '{"runs":[]}\n' ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$MOCK_DIR/ibmcloud"
export IBMCLOUD_API_KEY="test" # pragma: allowlist secret
rc=0
C503_OUT=$(PATH="$MOCK_DIR:$PATH" "${REPO_ROOT}/scripts/cancel_pg_runs.sh" us-south tenant/ "tenant/::pg-240404" "https://inst.us-south.backup-recovery.cloud.ibm.com" 2>&1) || rc=$?
unset IBMCLOUD_API_KEY
assert_eq "cancel_pg_runs transient 503 with 404-substring ID exits 0" "0" "$rc"
if ! grep -q "already deleted" <<< "$C503_OUT" && [[ -s "$SLEEP_LOG" ]]; then
  pass "cancel_pg_runs does not false-match 404 inside PG or request IDs"
else
  fail "cancel_pg_runs false-matched 404 substring: out='${C503_OUT}' sleeps='$(cat "$SLEEP_LOG" 2>/dev/null || true)'"
fi
rm -rf "$MOCK_DIR"

# wait_for_backup_run HTTP 500 retry + RETRY_PREEXISTING_FAILED_RUN HTTP 400 conflict recovery
MOCK_DIR=$(make_mock_env)
CNT_FILE="${MOCK_DIR}/cnt"
echo "0" > "$CNT_FILE"
cat > "$MOCK_DIR/curl" << EOF
#!/usr/bin/env bash
args="\$*"
if [[ "\$args" == *"/identity/token"* ]]; then
  printf '{"access_token":"tok-500"}\n'
  exit 0
fi
if [[ "\$args" == *"-X POST"* ]]; then
  printf '{"message":"active archival task conflict"}\n400\n'
  exit 0
fi
n=\$(cat "${CNT_FILE}")
n=\$((n + 1))
echo "\$n" > "${CNT_FILE}"
if [[ "\$n" -eq 1 ]]; then
  printf '{"message":"internal error"}\n500\n'
elif [[ "\$n" -eq 2 ]]; then
  printf '{"runs":[{"id":"run-failed-1","status":"Failed","archivalInfo":{"archivalTargetResults":[]}}]}\n200\n'
else
  printf '{"runs":[{"id":"run-ok-2","status":"Succeeded","objects":[{"object":{"name":"app-ns"},"localSnapshotInfo":{"snapshotInfo":{"status":"Succeeded","snapshotId":"snap-after-500-400"}}}]}]}\n200\n'
fi
EOF
chmod +x "$MOCK_DIR/curl"
export IBMCLOUD_API_KEY="test" # pragma: allowlist secret
rc=0
W500_OUT=$(PATH="$MOCK_DIR:$PATH" RETRY_PREEXISTING_FAILED_RUN="true" \
  "${REPO_ROOT}/scripts/wait_for_backup_run.sh" "https://inst.us-south.backup-recovery.cloud.ibm.com" "tenant/" "public" "inst-500" "pg-500" "5" "1" "$MOCK_DIR" 2>/dev/null) || rc=$?
unset IBMCLOUD_API_KEY
assert_eq "wait_for_backup_run recovers from HTTP 500 and retry-POST HTTP 400" "0" "$rc"
assert_eq "wait_for_backup_run returns snapshot after 500/400 recovery" "snap-after-500-400" "$(echo "$W500_OUT" | jq -r '.snapshot_id')"
rm -rf "$MOCK_DIR"

###############################################################################
# Summary
###############################################################################
echo ""
echo "Script unit tests complete: ${PASS_COUNT} passed, ${FAIL_COUNT} failed."
[[ "$FAIL_COUNT" -eq 0 ]]
