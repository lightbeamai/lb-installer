#!/usr/bin/env bash

UBUNTU_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$UBUNTU_DIR/.." && pwd)"
# shellcheck source=Ubuntu/common/kubelet-node-protection.sh
source "$UBUNTU_DIR/common/kubelet-node-protection.sh"

if [ "$EUID" -ne 0 ]; then
  echo "Please run as root."
  exit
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
apt-get install -y apt-transport-https ca-certificates curl gnupg-agent software-properties-common openssh-server apt-transport-https curl

curl -fsSL https://download.docker.com/linux/ubuntu/gpg | sudo apt-key add -

add-apt-repository \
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

mkdir -p /etc/docker
cat <<EOF > /etc/docker/daemon.json
{
  "exec-opts": ["native.cgroupdriver=systemd"]
}
EOF
systemctl restart docker
sleep 10
cgroup_driver_status=`docker info | grep -i "Cgroup Driver"  | grep systemd  | wc -l`
if [ $cgroup_driver_status == 1 ]; then
   echo "Docker cgroup driver is updated to systemd"
else
   echo "Failed to update docker cgroup driver is updated to systemd"
   exit 1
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
    systemctl status ufw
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
cat <<EOF | sudo tee /etc/sysctl.d/k8s.conf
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

echo "2. Install kubeadm, kubectl and kubelet for Kubernetes 1.33:"

# Complete cleanup first
rm -f /etc/apt/sources.list.d/kubernetes.list
rm -rf /etc/apt/keyrings
apt-get clean

# Install required packages
apt-get update -y
apt-get install -y apt-transport-https ca-certificates curl gpg

# Create keyrings directory
mkdir -p /etc/apt/keyrings

# Download Kubernetes signing key for v1.33
curl -fsSL https://pkgs.k8s.io/core:/stable:/v1.33/deb/Release.key | sudo gpg --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg

# Create repository file for v1.33
echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/v1.33/deb/ /" | sudo tee /etc/apt/sources.list.d/kubernetes.list

# Update package index
apt-get update -y

# Install Kubernetes 1.33 components
apt-get install -y kubelet=1.33.0-1.1 kubeadm=1.33.0-1.1 kubectl=1.33.0-1.1

# Enable and start kubelet
systemctl daemon-reload
systemctl enable kubelet
systemctl start kubelet

# Check kubelet status (it's normal for kubelet to be in crash loop before cluster init)
echo "Note: kubelet may show as failed until cluster is initialized - this is normal"
systemctl status kubelet --no-pager -l

serviceStatusCheck "kubelet.service" "False"

echo ""
echo "=== Kubelet Node Protection ==="
lb_print_kubelet_node_protection_summary
if [ -f /var/lib/kubelet/config.yaml ]; then
  echo "Detected /var/lib/kubelet/config.yaml. Applying local kubelet node protection settings..."
  if [ -x "$REPO_ROOT/scripts/apply-kubelet-node-protection.sh" ]; then
    "$REPO_ROOT/scripts/apply-kubelet-node-protection.sh"
  else
    echo "Post-join apply script is not executable at $REPO_ROOT/scripts/apply-kubelet-node-protection.sh"
    echo "After kubeadm join, run it manually from the lb-installer repository:"
    echo "  sudo $REPO_ROOT/scripts/apply-kubelet-node-protection.sh"
  fi
else
  echo "kubeadm join will fetch the cluster-level kubelet config created during kubeadm init."
  echo "For existing or manually joined nodes, run after join:"
  echo "  sudo $REPO_ROOT/scripts/apply-kubelet-node-protection.sh"
  echo "Then verify with:"
  echo "  sudo $REPO_ROOT/scripts/verify-kubelet-node-protection.sh"
fi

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
