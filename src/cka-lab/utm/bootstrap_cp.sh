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
# difference is the control-plane IP detection below. Keep CALICO_VERSION,
# POD_CIDR and the kubeadm flags in sync with ../bootstrap_cp.sh and with the
# Course 4 Initialize-C04M0*Lab.ps1 scripts.
#================================================================
CALICO_VERSION="v3.29.1"
POD_CIDR="192.168.0.0/16"

# UTM nodes have TWO NICs: the shared one (192.168.50.x, owns the default
# route) and a slirp one (10.0.2.x, used only by 'vagrant ssh'). `hostname -I`
# lists them in no guaranteed order, so ask the routing table which source
# address reaches the internet, and refuse anything off the lab subnet.
CP_IP=$(ip -4 route get 1.1.1.1 | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')
case "$CP_IP" in
  192.168.50.*) ;;
  *) echo "ERROR: control-plane IP '$CP_IP' is not on 192.168.50.0/24 (is the shared NIC configured? ./lab.sh ready)" >&2; exit 1 ;;
esac
echo "Control plane IP detected: $CP_IP"
echo "Workers will need this IP to join the cluster."
echo ""

echo "Initializing control plane..."
sudo kubeadm init \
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

echo ""
echo "Waiting for Calico to come up (calico-system/calico-node)..."
kubectl -n calico-system rollout status ds/calico-node --timeout=180s || \
  echo "WARN: calico-node not ready yet. Check 'kubectl -n calico-system get pods'."

echo ""
echo "Get join command (copy this to each worker):"
kubeadm token create --print-join-command
