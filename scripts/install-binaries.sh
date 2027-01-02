#!/bin/bash

# This script is stored in the kube-audit module because modules cannot access
# scripts placed in the root module when they are invoked individually.
# Placing it here also avoids duplicating the install-binaries script across modules.

set -o errexit
set -o pipefail

DIRECTORY=${1:-"/tmp"}
export PATH=$PATH:$DIRECTORY

# Fast-exit on air-gapped or pre-baked runners when all required CLI binaries
# and IBM Cloud CLI plugins are already installed locally.
has_required_plugins() {
  local plugins_json plugins_txt
  if plugins_json=$(ibmcloud plugin list --output json 2>/dev/null) \
    && echo "${plugins_json}" | jq -e 'type == "array" and any(.[]; .Name == "backup-recovery") and any(.[]; .Name == "container-service" or .Name == "kubernetes-service")' >/dev/null 2>&1; then
    return 0
  fi
  plugins_txt=$(ibmcloud plugin list 2>/dev/null || true)
  echo "${plugins_txt}" | grep -qiE 'backup-recovery' \
    && echo "${plugins_txt}" | grep -qiE 'container-service|kubernetes-service'
}

if command -v jq >/dev/null 2>&1 \
  && command -v kubectl >/dev/null 2>&1 \
  && command -v ibmcloud >/dev/null 2>&1 \
  && has_required_plugins; then
  echo "All required binaries and IBM Cloud CLI plugins are already installed — skipping download."
  exit 0
fi

# renovate: datasource=github-tags depName=terraform-ibm-modules/common-bash-library
TAG=v0.5.2
# Running multiple Terraform executions on the same environment that share a /tmp directory can lead to conflicts during script execution.
TMP_DIR=$(mktemp -d "${DIRECTORY}/common-bash-XXXXX")

echo "Downloading common-bash-library version ${TAG}."

# download common-bash-library
curl --silent \
    --connect-timeout 5 \
    --max-time 10 \
    --retry 3 \
    --retry-delay 2 \
    --retry-connrefused \
    --fail \
    --show-error \
    --location \
    --output "${TMP_DIR}/common-bash.tar.gz" \
    "https://github.com/terraform-ibm-modules/common-bash-library/archive/refs/tags/$TAG.tar.gz"

mkdir -p "${TMP_DIR}/common-bash-library"
tar -xzf "${TMP_DIR}/common-bash.tar.gz" -C "${TMP_DIR}"
rm -f "${TMP_DIR}/common-bash.tar.gz"

COMMON_BASH_DIR=$(find "${TMP_DIR}" -maxdepth 1 -type d -name "common-bash-library-*")
# The files are downloaded at runtime and do not exist when shellcheck runs.
# shellcheck disable=SC1091,SC1090
source "${COMMON_BASH_DIR}/common/common.sh"
# shellcheck disable=SC1091,SC1090
source "${COMMON_BASH_DIR}/ibmcloud/cli.sh"

echo "Installing jq."
install_jq "latest" "${DIRECTORY}" "true" || true
echo "Installing kubectl."
install_kubectl "latest" "${DIRECTORY}" "true" || true
echo "Installing ibmcloud."
install_ibmcloud "latest" "${DIRECTORY}" "true" || true
echo "Installing ibmcloud br plugin."
install_ibmcloud_plugins "br" "${DIRECTORY}" "true" || true
echo "Installing ibmcloud ks plugin."
install_ibmcloud_plugins "ks" "${DIRECTORY}" "true" || true

rm -rf "$TMP_DIR"

echo "Installation complete successfully"
