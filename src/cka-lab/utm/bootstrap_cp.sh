#!/bin/bash

set -euo pipefail

#================================================================
# CNI choice - Calico via the Tigera operator (pinned)
#
# This lab standardized on Calico in Course 2 Module 3, and every
# recorded module since assumes it. Calico is also the realistic
# choice: NetworkPolicy actually enforces, which Course 8 needs.
#
# Pod CIDR is 192.168.0.0/16 because that is what Calico's default
# Installation CR ships with. C02 M03 proves that alignment on
# camera, so changing it here would silently contradict a recorded
# module. If you swap in another CNI, change POD_CIDR to match that
# CNI's expected range (Flannel: 10.244.0.0/16, Cilium: configurable).
#
# CALICO_VERSION is pinned to a release tag - NOT 'master' - so
# re-provisioning a year from now installs the same manifests you
# taught against. Bump deliberately, not accidentally.
#
# NOTE: this is the UTM/macOS copy of ../bootstrap_cp.sh. The ONLY intended
# differences are the control-plane IP detection and the Calico address
# autodetection patch below. Keep CALICO_VERSION,
# POD_CIDR and the kubeadm flags in sync with ../bootstrap_cp.sh and with the
# Course 4 Initialize-C04M0*Lab.ps1 scripts.
#================================================================
CALICO_VERSION="v3.29.1"
POD_CIDR="192.168.0.0/16"

# UTM nodes have TWO NICs: the shared one (192.168.50.x, cluster traffic only)
# and a slirp one (10.0.2.15, identical on every node, owns the default route
# and the internet). A route-based lookup would now return 10.0.2.15, so pick the
# address that is on the lab subnet instead.
CP_IP=$(ip -4 -o addr show | awk '{print $4}' | grep '^192\.168\.50\.' | head -1 | cut -d/ -f1)
if [ -z "$CP_IP" ]; then
  echo "ERROR: no 192.168.50.x address found (is the shared NIC configured? ./lab.sh ready)" >&2
  exit 1
fi
echo "Control plane IP detected: $CP_IP"
echo "Workers will need this IP to join the cluster."
echo ""

echo "Initializing control plane..."
# Pin the control plane to the installed kubeadm version. Without this kubeadm picks the
# newest patch of the minor ("stable-1.34"), so a lab built at 1.34.6 would run a 1.34.13
# control plane under 1.34.6 kubelets.
K8S_VER="$(kubeadm version -o short)"
echo "Control plane version: $K8S_VER"
sudo kubeadm init \
  --kubernetes-version="$K8S_VER" \
  --apiserver-advertise-address="$CP_IP" \
  --pod-network-cidr="$POD_CIDR"

echo "Setting up kubeconfig..."
mkdir -p $HOME/.kube
sudo cp /etc/kubernetes/admin.conf $HOME/.kube/config
sudo chown $USER:$USER $HOME/.kube/config

echo "Installing CNI (Calico ${CALICO_VERSION} via Tigera operator)..."
# Two manifests, in order: the operator, then the Installation CR it watches.
kubectl create -f "https://raw.githubusercontent.com/projectcalico/calico/${CALICO_VERSION}/manifests/tigera-operator.yaml"
kubectl create -f "https://raw.githubusercontent.com/projectcalico/calico/${CALICO_VERSION}/manifests/custom-resources.yaml"

# UTM-only: Calico's default autodetection (first-found) would pick the slirp NIC
# (10.0.2.15, the same on every node) and break cross-node pod traffic. Pin it to
# the lab subnet. The Hyper-V copy does not need this.
kubectl patch installation default --type merge \
  -p '{"spec":{"calicoNetwork":{"nodeAddressAutodetectionV4":{"cidrs":["192.168.50.0/24"]}}}}'

echo ""
echo "Waiting for Calico to come up (calico-system/calico-node)..."
# The operator creates the calico-system namespace and the DaemonSet a little
# AFTER the manifests are applied; checking immediately prints a scary NotFound.
for _ in $(seq 1 60); do
  kubectl -n calico-system get ds/calico-node >/dev/null 2>&1 && break
  sleep 3
done
kubectl -n calico-system rollout status ds/calico-node --timeout=240s || \
  echo "WARN: calico-node not ready yet. Check 'kubectl -n calico-system get pods'."

echo ""
echo "Get join command (copy this to each worker):"
kubeadm token create --print-join-command
