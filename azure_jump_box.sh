#!/usr/bin/env bash
# Prepare an Azure jump box (Ubuntu 22.04 or 24.04 LTS, amd64 or arm64) for
# installing and operating Lightbeam on AKS.
#
# Installs: Azure CLI, kubectl, kubelogin, Helm, Docker, Terraform, git, jq,
# yq, kbld, unzip, python3 with pip and venv.
#
# Run as a sudo-capable user, or as root (e.g. from cloud-init custom_data):
#   curl -fsSL https://raw.githubusercontent.com/lightbeamai/lb-installer/master/azure_jump_box.sh | bash
#
# Versions can be overridden through the environment:
#   KUBECTL_MINOR (default 1.34; keep within one minor of the AKS cluster)
#   HELM_VERSION, TERRAFORM_VERSION, YQ_VERSION, KBLD_VERSION
#
# Python: lightbeam-chart's installer/lb-install.sh installs its requirements
# into a virtualenv on Ubuntu 24.04 (PEP 668), which needs python3-venv. This
# script installs that package (LA-27105).
set -euo pipefail

KUBECTL_MINOR="${KUBECTL_MINOR:-1.34}"
HELM_VERSION="${HELM_VERSION:-v3.13.1}"
TERRAFORM_VERSION="${TERRAFORM_VERSION:-1.7.4}"
YQ_VERSION="${YQ_VERSION:-v4.44.1}"
KBLD_VERSION="${KBLD_VERSION:-v0.37.2}"

if [[ $EUID -eq 0 ]]; then
  SUDO=""
else
  SUDO="sudo"
fi
export DEBIAN_FRONTEND=noninteractive

log() { echo "==> $*"; }

# shellcheck source=/dev/null
. /etc/os-release
if [[ "${ID:-}" != "ubuntu" ]]; then
  echo "This script supports Ubuntu only (found ${ID:-unknown})." >&2
  exit 1
fi

ARCH="$(dpkg --print-architecture)"
case "$ARCH" in
  amd64 | arm64) ;;
  *)
    echo "Unsupported architecture: $ARCH (need amd64 or arm64)." >&2
    exit 1
    ;;
esac

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# install_bin <path> <name>: install a downloaded binary into /usr/local/bin.
install_bin() {
  $SUDO install -m 0755 "$1" "/usr/local/bin/$2"
}

log "Installing base packages"
$SUDO apt-get update -y
$SUDO apt-get install -y \
  ca-certificates curl gnupg lsb-release wget unzip jq git \
  apt-transport-https software-properties-common \
  python3 python3-pip python3-venv python-is-python3

log "Installing Docker"
# Remove distro packages that conflict with Docker CE (only if installed).
docker_conflicts=()
for package in docker.io docker-doc docker-compose docker-compose-v2 podman-docker containerd runc; do
  if dpkg-query -W -f='${db:Status-Abbrev}' "$package" 2>/dev/null | grep -q '^ii'; then
    docker_conflicts+=("$package")
  fi
done
if ((${#docker_conflicts[@]})); then
  $SUDO apt-get remove -y "${docker_conflicts[@]}"
fi
$SUDO install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/ubuntu/gpg | $SUDO gpg --dearmor --yes -o /etc/apt/keyrings/docker.gpg
$SUDO chmod a+r /etc/apt/keyrings/docker.gpg
echo "deb [arch=${ARCH} signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu ${VERSION_CODENAME} stable" |
  $SUDO tee /etc/apt/sources.list.d/docker.list >/dev/null
$SUDO apt-get update -y
$SUDO apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin
if command -v systemctl >/dev/null && [[ -d /run/systemd/system ]]; then
  $SUDO systemctl enable --now docker || echo "Docker installed but could not be started."
fi
# Let the invoking user run docker without sudo (takes effect at next login).
target_user="${SUDO_USER:-${USER:-}}"
if [[ -n "$target_user" && "$target_user" != "root" ]]; then
  $SUDO usermod -aG docker "$target_user"
fi

log "Installing Azure CLI"
curl -fsSL https://aka.ms/InstallAzureCLIDeb | $SUDO bash

log "Installing kubectl ${KUBECTL_MINOR}.x"
kubectl_version="$(curl -fsSL "https://dl.k8s.io/release/stable-${KUBECTL_MINOR}.txt")"
curl -fsSL -o "$TMP/kubectl" "https://dl.k8s.io/release/${kubectl_version}/bin/linux/${ARCH}/kubectl"
install_bin "$TMP/kubectl" kubectl

log "Installing kubelogin (Entra ID sign-in for AKS)"
curl -fsSL -o "$TMP/kubelogin.zip" "https://github.com/Azure/kubelogin/releases/latest/download/kubelogin-linux-${ARCH}.zip"
unzip -q -o "$TMP/kubelogin.zip" -d "$TMP/kubelogin"
install_bin "$TMP/kubelogin/bin/linux_${ARCH}/kubelogin" kubelogin

log "Installing Helm ${HELM_VERSION}"
curl -fsSL -o "$TMP/helm.tar.gz" "https://get.helm.sh/helm-${HELM_VERSION}-linux-${ARCH}.tar.gz"
tar -xzf "$TMP/helm.tar.gz" -C "$TMP"
install_bin "$TMP/linux-${ARCH}/helm" helm

log "Installing Terraform ${TERRAFORM_VERSION}"
curl -fsSL -o "$TMP/terraform.zip" \
  "https://releases.hashicorp.com/terraform/${TERRAFORM_VERSION}/terraform_${TERRAFORM_VERSION}_linux_${ARCH}.zip"
unzip -q -o "$TMP/terraform.zip" -d "$TMP/terraform"
install_bin "$TMP/terraform/terraform" terraform

log "Installing yq ${YQ_VERSION} and kbld ${KBLD_VERSION}"
curl -fsSL -o "$TMP/yq" "https://github.com/mikefarah/yq/releases/download/${YQ_VERSION}/yq_linux_${ARCH}"
install_bin "$TMP/yq" yq
curl -fsSL -o "$TMP/kbld" "https://github.com/carvel-dev/kbld/releases/download/${KBLD_VERSION}/kbld-linux-${ARCH}"
install_bin "$TMP/kbld" kbld

# Default to the lightbeam namespace only once a kubeconfig exists
# (az aks get-credentials creates it).
if kubectl config current-context >/dev/null 2>&1; then
  kubectl config set-context --current --namespace lightbeam
fi

log "Installed versions"
# sed -n reads all input: head would exit early and, under pipefail, the
# writer's SIGPIPE (exit 141) would end the script.
az version --query '"azure-cli"' -o tsv | sed 's/^/azure-cli /'
kubectl version --client | sed -n 1p
kubelogin --version | sed -n 2p
helm version --short
terraform version | sed -n 1p
docker --version
yq --version
kbld version | sed -n 1p
python3 --version
git --version

log "Jump box ready. Next: az login (or az login --identity), then az aks get-credentials --resource-group <rg> --name <cluster> [--admin]."
