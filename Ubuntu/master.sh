#!/usr/bin/env bash
#
# Sets up a Lightbeam Kubernetes control-plane node on Ubuntu (Docker, Kubernetes, Calico,
# and the lightbeam.service systemd unit that port-forwards the Kong proxy on 80/443).
#
# Usage:
#   sudo bash master.sh [--hostname=<host>]
#
#   --hostname=<host>  Optional. The Lightbeam endpoint hostname for this cluster (the
#                       hostname Lightbeam is reached at).

UBUNTU_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=Ubuntu/common/kubelet-node-protection.sh
source "$UBUNTU_DIR/common/kubelet-node-protection.sh"

if [ "$EUID" -ne 0 ]; then
  echo "Please run as root."
  exit
fi

# Optional Lightbeam endpoint hostname for this cluster — see usage note above. Only
# consumed downstream by lightbeam.sh's health check; capturing it here is the point.
LB_HOSTNAME=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --hostname=*) LB_HOSTNAME="${1#*=}"; shift ;;
    --hostname) LB_HOSTNAME="${2:-}"; shift 2 ;;
    *) echo "Unrecognized argument: $1" >&2; exit 1 ;;
  esac
done
if [[ -n "$LB_HOSTNAME" && ! "$LB_HOSTNAME" =~ ^[A-Za-z0-9.-]+$ ]]; then
  echo "Invalid --hostname value: $LB_HOSTNAME" >&2
  exit 1
fi

TIMEOUT=300
SLEEP_INTERVAL=1
ULIMIT=1048576
# LA-27236: inotify limits (kernel default max_user_instances is 128)
INOTIFY_MAX_USER_INSTANCES=8192
INOTIFY_MAX_USER_WATCHES=1048576

echo "Hardening sshd..."
CURRENT_KEX=$(sshd -T | grep "^kexalgorithms" | awk '{print $2}')
CURRENT_GSSKEX=$(sshd -T | grep "^gssapikexalgorithms" | awk '{print $2}')

# Remove all DHE algorithms
HARDENED_KEX=$(echo "$CURRENT_KEX" | tr ',' '\n' | grep -v "diffie-hellman" | paste -sd ',' -)
if [ -z "$HARDENED_KEX" ]; then
  echo "No non-DHE KEX algorithms found — skipping hardening"
else
  # Handle GSSAPI KEX
  GSSKEX_LINE=""
  if [ -n "$CURRENT_GSSKEX" ]; then
    HARDENED_GSSKEX=$(echo "$CURRENT_GSSKEX" | tr ',' '\n' | grep -v "gss-group14\|gss-group16\|gss-gex" | paste -sd ',' -)
    if [ -z "$HARDENED_GSSKEX" ]; then
      echo "GSSAPIKexAlgorithms: empty after hardening — disabling GSSAPI KEX"
      GSSKEX_LINE="GSSAPIAuthentication no"
    else
      GSSKEX_LINE="GSSAPIKexAlgorithms $HARDENED_GSSKEX
GSSAPIAuthentication yes"
    fi
  else
    echo "GSSAPI KEX not supported on this system — skipping"
  fi

  echo "Writing config to /etc/ssh/sshd_config.d/kex-hardening.conf"
  cat > /etc/ssh/sshd_config.d/kex-hardening.conf << EOF
KexAlgorithms $HARDENED_KEX
$GSSKEX_LINE
EOF

  echo "Validating config..."
  if sshd -t; then
    echo "Config valid — restarting SSH"
    systemctl restart ssh || systemctl restart sshd
  else
    echo "Config invalid — reverting"
    rm /etc/ssh/sshd_config.d/kex-hardening.conf
    echo -e "\e[31mSSH hardening failed\e[0m"
  fi
fi

# Remove all older packages.
apt-get -y remove docker docker-engine docker.io containerd runc kubeadm kubelet kubectl

# Install docker.
apt-get update -y
apt-get install -y apt-transport-https ca-certificates curl gnupg-agent software-properties-common openssh-server

curl -fsSL https://download.docker.com/linux/ubuntu/gpg | apt-key add -

add-apt-repository -y \
   "deb [arch=amd64] https://download.docker.com/linux/ubuntu \
   $(lsb_release -cs) \
   stable"

apt-get update -y
apt-get install docker-ce docker-ce-cli containerd.io -y
docker_status=`systemctl status docker | grep "running" | wc -l`
echo "$docker_status"
if [ $docker_status == 1 ]; then
   echo "Docker installed and running .."
else
   echo "Docker installed but not running.."
fi

# The Container runtimes explains that the systemd driver is recommended for kubeadm based setups instead of the
# kubelet's default cgroupfs driver, because kubeadm manages the kubelet as a systemd service.
mkdir -p /etc/docker
cat <<EOF > /etc/docker/daemon.json
{
  "exec-opts": ["native.cgroupdriver=systemd"]
}
EOF
systemctl restart docker
sleep 10
cgroupdriver_status=`docker info | grep -i "Cgroup Driver"  | grep systemd  | wc -l`
if [ $cgroupdriver_status == 1 ]; then
   echo "Docker cgroup driver is updated to systemd"
else
   echo "Failed to update docker cgroup driver is updated to systemd"
   exit 1
fi

# Set up monthly Docker prune cron job (runs at 3 AM on the 1st of every month)
echo "Setting up Docker prune cron job..."
if ! crontab -l 2>/dev/null | grep -q "docker system prune"; then
  (crontab -l 2>/dev/null; echo "0 3 1 * * /usr/bin/docker system prune -af > /var/log/docker_prune.log 2>&1") | crontab -
  echo "Docker prune cron job added."
else
  echo "Docker prune cron job already exists. Skipping."
fi

# Disable Swap Permanently.
swapoff -a                 # Disable all devices marked as swap in /etc/fstab.
sed -e '/swap/ s/^#*/#/' -i /etc/fstab   # Comment the correct mounting point.
systemctl mask swap.target               # Completely disabled.

# SELinux is not default on Ubuntu, but disable if present
if command -v setenforce >/dev/null 2>&1; then
    setenforce 0
    sed -i 's/^SELINUX=enforcing$/SELINUX=permissive/' /etc/selinux/config
fi

# Ubuntu uses ufw, not firewalld by default
if systemctl is-enabled ufw >/dev/null 2>&1; then
    ufw disable
else
    echo "UFW not enabled, skipping firewall disable"
fi

# Containerd needs to be configured to use systemd cgroup driver to align with kubelet's cgroup management.
# The SystemdCgroup setting tells containerd to use systemd to manage container cgroups instead of cgroupfs.
mkdir -p /etc/containerd
containerd config default | tee /etc/containerd/config.toml > /dev/null
sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml

# Configure open file descriptor ulimit
# Done here at node setup time so containerd starts with the correct limit
# from the very first launch — no DaemonSet run required after cluster init.
#
# Two settings must be raised in order (each acts as a ceiling for the next):
#   1. fs.nr_open  — kernel hard ceiling; no process can exceed this
#   2. LimitNOFILE — containerd's systemd service limit, inherited by all pods
echo "Configuring open file descriptor ulimit to $ULIMIT..."

# Step 1: raise and persist the kernel ceiling
sysctl -w fs.nr_open=$ULIMIT
sed -i '/^fs\.nr_open/d' /etc/sysctl.conf
echo "fs.nr_open = $ULIMIT" >> /etc/sysctl.conf
echo "  [OK] fs.nr_open set to $ULIMIT"

# Step 2: write the containerd systemd drop-in
mkdir -p /etc/systemd/system/containerd.service.d
cat <<EOF > /etc/systemd/system/containerd.service.d/ulimits.conf
[Service]
LimitNOFILE=$ULIMIT
EOF
echo "  [OK] containerd drop-in written"

# Step 3 (LA-27236): raise and persist the inotify limits. The kernel default
# fs.inotify.max_user_instances (128) is shared by every root process on the node, including
# containerd, kubelet and root containers. Under normal LightBeam load it runs out, the next
# containerd restart then fails ("failed to create fsnotify watcher: too many open files") and
# the node goes NotReady. Never lowers a value that is already higher.
CUR_INSTANCES=$(sysctl -n fs.inotify.max_user_instances 2>/dev/null || echo 0)
CUR_WATCHES=$(sysctl -n fs.inotify.max_user_watches 2>/dev/null || echo 0)
if [ "$CUR_INSTANCES" -lt "$INOTIFY_MAX_USER_INSTANCES" ]; then CUR_INSTANCES=$INOTIFY_MAX_USER_INSTANCES; fi
if [ "$CUR_WATCHES" -lt "$INOTIFY_MAX_USER_WATCHES" ]; then CUR_WATCHES=$INOTIFY_MAX_USER_WATCHES; fi
cat <<EOF > /etc/sysctl.d/99-inotify.conf
fs.inotify.max_user_instances = $CUR_INSTANCES
fs.inotify.max_user_watches = $CUR_WATCHES
EOF
sysctl -w fs.inotify.max_user_instances=$CUR_INSTANCES
sysctl -w fs.inotify.max_user_watches=$CUR_WATCHES
echo "  [OK] inotify limits set to $CUR_INSTANCES / $CUR_WATCHES"

# Reload systemd so it picks up the new drop-in before the restart below
systemctl daemon-reload

systemctl restart containerd

# Load necessary kernel modules.
modprobe overlay
modprobe br_netfilter

# Make kernel modules persistent
cat <<EOF > /etc/modules-load.d/k8s.conf
overlay
br_netfilter
EOF

# Set required sysctl parameters.
cat <<EOF > /etc/sysctl.d/k8s.conf
net.bridge.bridge-nf-call-iptables  = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward                 = 1
EOF

sysctl --system

export dotCount=0
export maxDots=15
function showMessage() { # This function prints dots with message and used in a loop while waiting for a condition.
  msg=$1
  dc=$dotCount
  if [ $dc = 0 ]; then
    i=0
    len=${#msg}
    len=$[$len+$maxDots]
    b=""
    while [ $i -ne $len ]
    do
      b="$b "
      i=$[$i+1]
    done
    echo -e -n "\r$b"
    dc=1
  else
    msg="$msg"
    i=0
    while [ $i -ne $dc ]
    do
      msg="$msg."
      i=$[$i+1]
    done
    dc=$[$dc+1]
    if [ $dc = $maxDots ]; then
      dc=0
    fi
  fi
  export dotCount=$dc
  echo -e -n "\r$msg"
}

function serviceStatusCheck() {
    # This function checks service is active or inactive.
    timeCheck=0
    while true
      do
        service=$1
        exit_required=$2
        # Strip ANSI escape sequences and get clean output
        DOCKER_SERVICE_STATUS="$(systemctl is-active $service 2>/dev/null | sed 's/\x1b\[[0-9;]*m//g' | tr -d '\r')"
        if [ "${DOCKER_SERVICE_STATUS}" = "active" ]; then
          echo ""
          echo "$service running.."
          break
        fi
        showMessage "$service status check"
        sleep $SLEEP_INTERVAL
        timeCheck=$[timeCheck+$SLEEP_INTERVAL]
        if [ $timeCheck -gt $TIMEOUT ]; then
          echo ""
          echo "$service not running, Timeout error."
          echo ""
          if [ "${exit_required}" = "True" ]; then
            exit 1
          fi
          break
        fi
      done
}

echo "2. Install kubeadm, kubectl and kubelet:"

# Complete cleanup first
rm -f /etc/apt/sources.list.d/kubernetes.list
rm -rf /etc/apt/keyrings
apt-get clean

# Install required packages
apt-get update -y
apt-get install -y apt-transport-https ca-certificates curl gpg

# Create keyrings directory
mkdir -p /etc/apt/keyrings

# Download Kubernetes signing key for v1.33 (method that avoids control characters)
curl -fsSL https://pkgs.k8s.io/core:/stable:/v1.33/deb/Release.key -o /tmp/k8s-key.gpg
gpg --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg /tmp/k8s-key.gpg
rm -f /tmp/k8s-key.gpg

# Create repository file manually for v1.33 (avoids echo/tee control character issues)
cat > /etc/apt/sources.list.d/kubernetes.list << 'REPO_EOF'
deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/v1.33/deb/ /
REPO_EOF

# Update package index
apt-get update -y

# Install Kubernetes 1.33 components with specific versions
apt-get install -y kubelet=1.33.0-1.1 kubeadm=1.33.0-1.1 kubectl=1.33.0-1.1

# Enable and start kubelet
systemctl daemon-reload
systemctl enable kubelet
systemctl start kubelet

# Check kubelet status (it's normal for kubelet to be in crash loop before cluster init)
echo "Note: kubelet may show as failed until cluster is initialized - this is normal"
systemctl status kubelet --no-pager -l

echo "3. Setup helm"
curl -L -O https://get.helm.sh/helm-v3.13.1-linux-amd64.tar.gz && tar -xvf helm-v3.13.1-linux-amd64.tar.gz && mv linux-amd64/helm /usr/local/bin/ && rm -rf helm-v3.13.1-linux-amd64.tar.gz linux-amd64
helm version

echo "4. Initialize kubernetes cluster:"
# Create the kubeadm config file with hardened security settings
cat <<EOF > kubeadm-config.yaml
apiVersion: kubeadm.k8s.io/v1beta3
kind: InitConfiguration
nodeRegistration:
  kubeletExtraArgs:
    cgroup-driver: "systemd"
---
apiVersion: kubeadm.k8s.io/v1beta3
kind: ClusterConfiguration
kubernetesVersion: "v1.33.0"
networking:
  serviceSubnet: "10.200.0.0/16"
  podSubnet: "192.168.0.0/16"
apiServer:
  extraArgs:
    tls-min-version: "VersionTLS12"
    tls-cipher-suites: "TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384,TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256,TLS_ECDHE_RSA_WITH_CHACHA20_POLY1305,TLS_AES_256_GCM_SHA384,TLS_AES_128_GCM_SHA256,TLS_CHACHA20_POLY1305_SHA256"
etcd:
  local:
    extraArgs:
      cipher-suites: "TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384,TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256"
EOF
lb_render_kubelet_configuration >> kubeadm-config.yaml
lb_print_kubelet_node_protection_summary

echo "Validating kubeadm-config.yaml..."
if kubeadm config images list --config kubeadm-config.yaml >/dev/null; then
  echo "kubeadm-config.yaml is valid."
else
  echo "ERROR: kubeadm-config.yaml failed kubeadm validation."
  exit 1
fi

kubeadm init --config kubeadm-config.yaml

# Setup kubectl for root user
rm -rf $HOME/.kube
mkdir -p $HOME/.kube && cp -i /etc/kubernetes/admin.conf $HOME/.kube/config && chown $(id -u):$(id -g) $HOME/.kube/config

echo "5. Install network driver:"
# Use Calico v3.30.0 which is compatible with Kubernetes 1.33
curl https://raw.githubusercontent.com/projectcalico/calico/v3.30.0/manifests/calico.yaml -O && kubectl apply -f calico.yaml

# Wait for nodes to be ready
timecheck=0
while true
  do
    readyNodeCount=$(kubectl get nodes --no-headers 2>/dev/null | grep -c "Ready" || echo "0")
    if [[ "$readyNodeCount" -ge 1 ]] ; then
      echo ""
      echo "Nodes are ready."
      kubectl get nodes
      break
    fi
    showMessage "Checking node status"
    sleep $SLEEP_INTERVAL
    timecheck=$[$timecheck+$SLEEP_INTERVAL]
    if [ $timecheck -gt $TIMEOUT ]; then
      echo ""
      echo "ERROR: Nodes are not ready.. Timeout error."
      echo ""
      kubectl get nodes
      exit 1
    fi
  done

# Setup python3 - Ubuntu 24.04 may not have python3 symlinked to python
if [ ! -f /usr/bin/python ]; then
    ln -s /usr/bin/python3 /usr/bin/python
fi
apt install python3-pip python3-virtualenv -y

# Create lightbeam namespace if it doesn't exist
kubectl create namespace lightbeam --dry-run=client -o yaml | kubectl apply -f -

# Set default namespace as lightbeam
kubectl config set-context --current --namespace=lightbeam

echo "Done! Ready to deploy LightBeam Cluster!!"

# Linux Command History with date and time and common aliases
grep -qxF 'export HISTTIMEFORMAT="%d/%m/%y %T "' ~/.bashrc || echo 'export HISTTIMEFORMAT="%d/%m/%y %T "' >> ~/.bashrc
grep -qxF 'export HISTSIZE=10000' ~/.bashrc || echo 'export HISTSIZE=10000' >> ~/.bashrc
grep -qxF 'export HISTFILESIZE=10000' ~/.bashrc || echo 'export HISTFILESIZE=10000' >> ~/.bashrc
grep -qxF 'export HISTCONTROL=ignoreboth' ~/.bashrc || echo 'export HISTCONTROL=ignoreboth' >> ~/.bashrc
grep -qxF 'shopt -s histappend' ~/.bashrc || echo 'shopt -s histappend' >> ~/.bashrc
grep -qxF 'alias k=kubectl' ~/.bashrc || echo 'alias k=kubectl' >> ~/.bashrc

# Display cluster info
echo ""
echo "=== Cluster Information ==="
kubectl cluster-info
echo ""
echo "=== Node Status ==="
kubectl get nodes -o wide
echo ""
echo "=== System Pods ==="
kubectl get pods -n kube-system
kubectl config set-context --current --namespace=lightbeam

# Ensure bash-completion is available
if ! type _init_completion >/dev/null 2>&1; then
    # Try to install if system is Debian/Ubuntu
    if [ -f /etc/debian_version ]; then
        echo "Installing bash-completion..."
        apt-get update -y
        apt-get install -y bash-completion
    else
        echo "bash-completion not installed and cannot auto-install."
    fi
fi

# Load bash-completion if present
if [ -f /etc/bash_completion ]; then
    . /etc/bash_completion
elif [ -f /usr/share/bash-completion/bash_completion ]; then
    . /usr/share/bash-completion/bash_completion
fi

# Enable kubectl autocompletion
if command -v kubectl >/dev/null 2>&1; then
    source <(kubectl completion bash)
else
    echo "kubectl not found in PATH. Autocomplete not enabled."
fi

# Optional: Add 'k' alias
alias k=kubectl
complete -o default -F __start_kubectl k

# Create Lightbeam systemd service and script
tee /usr/local/bin/lightbeam.sh > /dev/null <<'EOF'
#!/usr/bin/env bash

trap 'kill $(jobs -p)' EXIT
/usr/bin/kubectl port-forward service/kong-proxy -n lightbeam --address 0.0.0.0 80:80 443:443 --kubeconfig /root/.kube/config &
PID=$!

/bin/systemd-notify --ready

# LB_HOSTNAME_HEADER is filled in below (sed) from master.sh's --hostname flag, if given.
LB_HOSTNAME_HEADER="__LB_HOSTNAME__"
CURL_HOST_ARGS=()
if [[ -n "$LB_HOSTNAME_HEADER" ]]; then
  CURL_HOST_ARGS=(-H "Host: $LB_HOSTNAME_HEADER")
fi

while(true); do
    FAIL=0
    kill -0 $PID
    if [[ $? -ne 0 ]]; then FAIL=1; fi

    status_code=$(curl -s -o /dev/null -w "%{http_code}" "${CURL_HOST_ARGS[@]}" http://localhost/api/health)
    curl_exit=$?
    echo "Lightbeam cluster health check: $status_code (curl exit: $curl_exit)"
    if [[ $curl_exit -ne 0 || ( $status_code -ne 200 && $status_code -ne 301 ) ]]; then
        FAIL=1
    fi

    if [[ $FAIL -eq 0 ]]; then /bin/systemd-notify WATCHDOG=1; fi
    sleep 1
done
EOF
sed -i "s|__LB_HOSTNAME__|${LB_HOSTNAME}|" /usr/local/bin/lightbeam.sh
chmod ugo+x /usr/local/bin/lightbeam.sh

tee /etc/systemd/system/lightbeam.service > /dev/null <<'EOF'
[Unit]
Description=LightBeam Application
After=network-online.target
Wants=network-online.target systemd-networkd-wait-online.service

StartLimitIntervalSec=500
StartLimitBurst=10000

[Service]
Type=notify
Restart=always
RestartSec=1
TimeoutSec=5
WatchdogSec=5
ExecStart=/usr/local/bin/lightbeam.sh

[Install]
WantedBy=multi-user.target
EOF

echo "Systemd service file /etc/systemd/system/lightbeam.service has been created."

# Reload systemd, enable and start the service
systemctl daemon-reload
systemctl enable lightbeam.service
systemctl start lightbeam.service

# Mark packages on hold to avoid an auto upgrade.
apt-mark hold kubelet
apt-mark hold kubectl
apt-mark hold kubeadm
apt-mark hold containerd.io
apt-mark hold docker-buildx-plugin
apt-mark hold docker-ce
apt-mark hold docker-ce-cli
apt-mark hold docker-ce-rootless-extras
apt-mark hold docker-compose-plugin
apt-mark hold snapd
apt-mark hold systemd
apt-mark hold systemd-sysv
apt-mark hold systemd-timesyncd

# Verify ulimit was applied correctly
echo ""
echo "=== Ulimit Verification ==="
ACTUAL_NR_OPEN=$(sysctl -n fs.nr_open)
CONTAINERD_PID=$(pidof containerd | cut -d" " -f1)
ACTUAL_LIMIT=$(grep "Max open files" /proc/$CONTAINERD_PID/limits | awk '{print $5}')
echo "  fs.nr_open              : $ACTUAL_NR_OPEN  (expected $ULIMIT)"
echo "  containerd LimitNOFILE  : $ACTUAL_LIMIT  (expected $ULIMIT)"
if [ "$ACTUAL_NR_OPEN" -eq "$ULIMIT" ] && [ "$ACTUAL_LIMIT" -eq "$ULIMIT" ]; then
    echo "  [OK] Ulimit configured correctly."
else
    echo "  [WARN] Ulimit mismatch — run installer/ulimit-daemonset.py to correct worker nodes."
fi

# Verify inotify limits (LA-27236)
ACTUAL_INSTANCES=$(sysctl -n fs.inotify.max_user_instances 2>/dev/null || echo 0)
ACTUAL_WATCHES=$(sysctl -n fs.inotify.max_user_watches 2>/dev/null || echo 0)
echo "  fs.inotify.max_user_instances : $ACTUAL_INSTANCES  (expected >= $INOTIFY_MAX_USER_INSTANCES)"
echo "  fs.inotify.max_user_watches   : $ACTUAL_WATCHES  (expected >= $INOTIFY_MAX_USER_WATCHES)"
if [ "$ACTUAL_INSTANCES" -ge "$INOTIFY_MAX_USER_INSTANCES" ] && [ "$ACTUAL_WATCHES" -ge "$INOTIFY_MAX_USER_WATCHES" ]; then
    echo "  [OK] inotify limits configured correctly."
else
    echo "  [WARN] inotify limits too low — check /etc/sysctl.d/99-inotify.conf and run: sysctl --system"
fi
