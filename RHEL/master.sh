#!/usr/bin/env bash
#
# Sets up a Lightbeam Kubernetes control-plane node on RHEL (Docker, Kubernetes, Calico,
# and the lightbeam.service systemd unit that port-forwards the Kong proxy on 80/443).
#
# Usage:
#   sudo bash master.sh [--hostname=<host>]
#
#   --hostname=<host>  Optional. The Lightbeam endpoint hostname for this cluster (the
#                       hostname Lightbeam is reached at).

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

sudo yum update -y

ULIMIT=1048576
# LA-27236: inotify limits (kernel default max_user_instances is 128)
INOTIFY_MAX_USER_INSTANCES=8192
INOTIFY_MAX_USER_WATCHES=1048576

grep -qxF 'export PATH="/usr/local/bin:$PATH"' ~/.bashrc || echo 'export PATH="/usr/local/bin:$PATH"' >> ~/.bashrc
source ~/.bashrc

echo "Installing docker"
sudo dnf config-manager --add-repo=https://download.docker.com/linux/rhel/docker-ce.repo
sudo dnf install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
sudo systemctl enable --now docker
sudo systemctl start docker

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

# Containerd needs to be configured to use systemd cgroup driver to align with kubelet's cgroup management.
# The SystemdCgroup setting tells containerd to use systemd to manage container cgroups instead of cgroupfs.
# containerd.io is already installed above via the Docker repo — no separate install needed.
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

# Create the .conf file to load the modules at bootup
cat <<EOF | sudo tee /etc/modules-load.d/k8s.conf
overlay
br_netfilter
EOF

sudo modprobe overlay
sudo modprobe br_netfilter

# Set up required sysctl params, these persist across reboots.
cat <<EOF | sudo tee /etc/sysctl.d/k8s.conf
net.bridge.bridge-nf-call-iptables  = 1
net.ipv4.ip_forward                 = 1
net.bridge.bridge-nf-call-ip6tables = 1
EOF

sudo sysctl --system
echo '1' > /proc/sys/net/bridge/bridge-nf-call-iptables

# Disable Swap Permanently.
swapoff -a                 # Disable all devices marked as swap in /etc/fstab.
sed -e '/swap/ s/^#*/#/' -i /etc/fstab   # Comment the correct mounting point.
systemctl mask swap.target               # Completely disabled.

sudo setenforce 0
sudo sed -i 's/^SELINUX=enforcing$/SELINUX=permissive/' /etc/selinux/config
systemctl disable --now firewalld

TIMEOUT=300
SLEEP_INTERVAL=1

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
        DOCKER_SERVICE_STATUS="$(systemctl is-active $service)"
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
        fi
      done
}

dnf makecache

echo "Installing kubeadm, kubectl and kubelet:"
cat <<EOF | sudo tee /etc/yum.repos.d/kubernetes.repo
[kubernetes]
name=Kubernetes
baseurl=https://pkgs.k8s.io/core:/stable:/v1.34/rpm/
enabled=1
gpgcheck=1
repo_gpgcheck=1
gpgkey=https://pkgs.k8s.io/core:/stable:/v1.34/rpm/repodata/repomd.xml.key
exclude=kubelet kubeadm kubectl cri-tools kubernetes-cni
EOF
rpm --import https://pkgs.k8s.io/core:/stable:/v1.34/rpm/repodata/repomd.xml.key
sudo dnf install -y kubelet kubeadm kubectl --disableexcludes=kubernetes
sudo systemctl enable --now kubelet
sudo systemctl start kubelet &
serviceStatusCheck "kubelet.service" "False"
echo "kubelet Service is $(systemctl is-active kubelet)"
echo "kubeadm reset"
sudo yes | kubeadm reset

echo "Setup helm"
curl -L -O https://get.helm.sh/helm-v3.13.1-linux-amd64.tar.gz && tar -xvf helm-v3.13.1-linux-amd64.tar.gz && mv linux-amd64/helm /usr/local/bin/ && rm helm-v3.13.1-linux-amd64.tar.gz
helm version

echo "Initialize kubernetes cluster:"
kubeadm init --pod-network-cidr=192.168.0.0/16 --cri-socket unix:///run/containerd/containerd.sock
rm -rf $HOME/.kube
mkdir -p $HOME/.kube && cp -f /etc/kubernetes/admin.conf $HOME/.kube/config && chown $(id -u):$(id -g) $HOME/.kube/config

echo "Installing network driver:"
curl https://raw.githubusercontent.com/projectcalico/calico/v3.29.0/manifests/calico.yaml -O && kubectl apply -f calico.yaml

while true
  do
    readyNodeCount=$(kubectl get nodes | grep "Ready" | awk '$2' | wc -l)
    if [[ "$readyNodeCount" -ge 1 ]] ; then
      echo "Nodes are ready."
      break
    fi
    showMessage "Checking node status"
    sleep $SLEEP_INTERVAL
    timecheck=$[$timecheck+$SLEEP_INTERVAL]
    if [ $timecheck -gt $TIMEOUT ]; then
      echo ""
      echo "ERROR: Nodes are not ready.. Timeout error."
      echo ""
      exit 1
    fi
  done

# Check calico ippool config, patch vxlanMode to Always if IpIpMode is not allowed.
kubectl wait --for condition=established --timeout=60s crd/ippools.crd.projectcalico.org
IPIP_MODE=$(kubectl get ippool default-ipv4-ippool -o jsonpath='{.spec.ipipMode}')
if [[ "$IPIP_MODE" == "Never" ]]; then
    kubectl patch ippool default-ipv4-ippool --type merge -p '{"spec":{"vxlanMode":"Always"}}'
    echo "Patched vxlanMode to Always"
    kubectl rollout restart daemonset calico-node -n kube-system
    kubectl rollout status daemonset calico-node -n kube-system --timeout=120s
else
    echo "ipipMode is $IPIP_MODE, skipping patch"
fi

# Setup python3.
sudo cp /usr/bin/python3 /usr/local/bin/python
sudo dnf install -y python3-pip wget git

cat <<'EOF' > /usr/local/bin/lightbeam.sh
#!/usr/bin/env bash

trap 'kill $(jobs -p)' EXIT

/usr/bin/kubectl port-forward service/kong-proxy -n lightbeam --address 0.0.0.0 80:80 --kubeconfig /root/.kube/config &
PID1=$!

/usr/bin/kubectl port-forward service/kong-proxy -n lightbeam --address 0.0.0.0 443:443 --kubeconfig /root/.kube/config &
PID2=$!

/bin/systemd-notify --ready

# LB_HOSTNAME_HEADER is filled in below (sed) from master.sh's --hostname flag, if given.
LB_HOSTNAME_HEADER="__LB_HOSTNAME__"
CURL_HOST_ARGS=()
if [[ -n "$LB_HOSTNAME_HEADER" ]]; then
  CURL_HOST_ARGS=(-H "Host: $LB_HOSTNAME_HEADER")
fi

while true; do
    FAIL=0

    kill -0 $PID1
    if [[ $? -ne 0 ]]; then FAIL=1; fi

    kill -0 $PID2
    if [[ $? -ne 0 ]]; then FAIL=1; fi

    status_code=$(curl -s -o /dev/null -w "%{http_code}" "${CURL_HOST_ARGS[@]}" http://localhost/api/health)
    echo "Lightbeam cluster health check: $status_code"
    if [[ $? -ne 0 || $status_code -ne 200 ]]; then FAIL=1; fi

    if [[ $FAIL -eq 0 ]]; then /bin/systemd-notify WATCHDOG=1; fi

    sleep 1
done
EOF

sed -i "s|__LB_HOSTNAME__|${LB_HOSTNAME}|" /usr/local/bin/lightbeam.sh

echo "Script /usr/local/bin/lightbeam.sh has been created."
chmod ugo+x /usr/local/bin/lightbeam.sh

cat <<EOF > /etc/systemd/system/lightbeam.service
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

# Set default namespace as lightbeam
kubectl config set-context --current --namespace lightbeam
echo "Done! Ready to deploy LightBeam Cluster!!"

# Pin packages to avoid auto upgrade.
sudo dnf install -y python3-dnf-plugin-versionlock
sudo dnf versionlock add kubelet kubeadm kubectl docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin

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
    echo "  [WARN] Ulimit mismatch — check systemd applied the drop-in:"
    echo "         systemctl show containerd | grep LimitNOFILE"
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
