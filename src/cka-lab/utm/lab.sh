#!/usr/bin/env bash
#================================================================
# lab.sh - CKA lab control for macOS + UTM (Vagrant provider vagrant_utm)
#
# One script, subcommands, replacing the Hyper-V PowerShell wrappers:
#   Start-CkaLab          -> ./lab.sh up
#   Stop-CkaLab           -> ./lab.sh halt
#   Get-CkaLabStatus      -> ./lab.sh status          (bare ./lab.sh = status)
#   Get-CkaConnectionInfo -> ./lab.sh info
#   Test-CkaLabReady      -> ./lab.sh ready
#   Save-CkaSnapshot      -> ./lab.sh save [name]
#   Restore-CkaSnapshot   -> ./lab.sh restore [name]
#   Get/Remove-CkaSnapshot-> ./lab.sh snapshots | delete <name>
#   Build-M02UpgradeLab   -> ./lab.sh build-m02 [pkg-version]
#   (new)                 -> ./lab.sh doctor | bootstrap | destroy | ssh <node>
#
# Written for macOS's stock bash 3.2: no associative arrays, no mapfile,
# no ${var,,}. Keep it that way.
#
# Node names/IPs: keep in sync with Vagrantfile (NODES) and lib/CkaLab.ps1.
#================================================================
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$HERE/../lib"
cd "$HERE" || exit 1
export VAGRANT_DEFAULT_PROVIDER=utm
# Always resolve the Vagrantfile next to this script, whatever the caller's cwd/env.
export VAGRANT_CWD="$HERE"
# A stray VAGRANT_VAGRANTFILE in the caller's shell (e.g. Vagrantfile.utm) hides ours.
export VAGRANT_VAGRANTFILE="Vagrantfile"

NODES="control1 worker1 worker2"
node_ip() {
  case "$1" in
    control1) echo 192.168.50.10 ;;
    worker1)  echo 192.168.50.11 ;;
    worker2)  echo 192.168.50.12 ;;
    *) return 1 ;;
  esac
}

PLUGIN_PINNED="0.2.1"
UTM_MIN="5.0.6"
VAGRANT_MIN="2.4"
DEFAULT_SNAPSHOT="pre-cluster"
M02_SNAPSHOT="m02-pre-upgrade"
M02_PKG_DEFAULT="1.34.6-1.1"

# --- output: every line is labeled, so meaning never rides on color ----------
step() { printf '\n>>> %s\n\n' "$*"; }
ok()   { printf '[OK] %s\n' "$*"; }
info() { printf '[INFO] %s\n' "$*"; }
warn() { printf '[WARN] %s\n' "$*" >&2; }
err()  { printf '[ERROR] %s\n' "$*" >&2; }
die()  { err "$*"; exit 1; }

# ver_ge A B -> true when dotted version A >= B
ver_ge() {
  awk -v a="$1" -v b="$2" 'BEGIN{
    na=split(a,x,"."); nb=split(b,y,"."); n=(na>nb)?na:nb
    for(i=1;i<=n;i++){ xi=x[i]+0; yi=y[i]+0
      if(xi>yi) exit 0; if(xi<yi) exit 1 }
    exit 0 }'
}

confirm() { # confirm "prompt" -> 0 only on exact "yes"; --yes anywhere skips
  [ "${ASSUME_YES:-0}" = "1" ] && return 0
  local reply
  read -r -p "$1 Type 'yes' to continue: " reply
  [ "$reply" = "yes" ]
}

# --- host checks -----------------------------------------------------------
host_check() { # host_check [verbose]; returns nonzero on any hard failure
  local verbose="${1:-}" bad=0 v
  if [ "$(uname -s)" != "Darwin" ] && [ "${CKA_LAB_ALLOW_NON_MAC:-0}" != "1" ]; then
    err "This lab variant is for macOS (UTM). Hyper-V/Windows users: use ../ (the PowerShell lab)."
    return 1
  fi
  if ! command -v vagrant >/dev/null 2>&1; then
    err "vagrant not found. Install: brew install --cask vagrant"
    return 1
  fi
  v="$(vagrant --version | awk '{print $2}')"
  if ver_ge "$v" "$VAGRANT_MIN"; then
    [ -n "$verbose" ] && ok "Vagrant $v (>= $VAGRANT_MIN)"
  else
    err "Vagrant $v is older than $VAGRANT_MIN"; bad=1
  fi
  v="$(vagrant plugin list 2>/dev/null | awk '/^vagrant_utm /{gsub(/[(),]/,"",$2); print $2}')"
  if [ -z "$v" ]; then
    err "vagrant_utm plugin is not installed. See README.md > Install (pinned $PLUGIN_PINNED)."; bad=1
  else
    [ -n "$verbose" ] && ok "vagrant_utm plugin $v"
    [ "$v" != "$PLUGIN_PINNED" ] && warn "vagrant_utm is $v; this lab was written against $PLUGIN_PINNED"
  fi
  if [ "$(uname -s)" = "Darwin" ]; then
    if [ ! -d /Applications/UTM.app ]; then
      err "UTM.app not found in /Applications. Install: brew install --cask utm"; bad=1
    else
      v="$(defaults read /Applications/UTM.app/Contents/Info CFBundleShortVersionString 2>/dev/null || echo 0)"
      if ver_ge "$v" "$UTM_MIN"; then
        [ -n "$verbose" ] && ok "UTM $v (>= $UTM_MIN, needed for snapshots and subnet pinning)"
      else
        err "UTM $v is older than $UTM_MIN (native snapshots + network API)"; bad=1
      fi
    fi
  fi
  return "$bad"
}

need_host() { host_check "" || exit 1; }

# --- VM helpers --------------------------------------------------------------
vm_state() { # prints running | stopped | not_created | ...
  local s
  s="$(vagrant status "$1" --machine-readable 2>/dev/null | awk -F, '$3=="state"{print $4; exit}')"
  echo "${s:-unknown}"
}

ping_ok() { ping -c 1 -t 2 "$1" >/dev/null 2>&1; } # macOS: -t = timeout seconds

has_snapshot() { # has_snapshot node name
  vagrant snapshot list "$1" 2>/dev/null \
    | sed -e 's/^==> [^:]*: //' -e 's/[[:space:]]*$//' \
    | grep -Fxq -- "$2"
}

require_all_created() { # atomic guard: abort before touching anything
  local n s missing=""
  for n in $NODES; do
    s="$(vm_state "$n")"
    if [ "$s" = "not_created" ] || [ "$s" = "unknown" ]; then
      err "  $n: $s"; missing="$missing $n"
    else
      ok "  $n: $s"
    fi
  done
  if [ -n "$missing" ]; then
    err "Aborted - VM(s) missing:$missing. Nothing was changed."
    info "Create the lab first with:  ./lab.sh up"
    exit 1
  fi
}

# --- subcommands -------------------------------------------------------------
cmd_up() {
  need_host
  local n any_new=0
  for n in $NODES; do [ "$(vm_state "$n")" = "not_created" ] && any_new=1; done
  if [ "$any_new" = "1" ]; then
    step "First boot: creating and provisioning the lab (box download + 3 provisions, ~15+ min)"
    vagrant up --provider=utm || die "vagrant up failed"
  else
    step "Starting CKA lab VMs (no re-provision)"
    vagrant up --no-provision --provider=utm || die "vagrant up failed"
  fi
  cmd_info
}

cmd_halt() {
  need_host
  step "Halting CKA lab VMs"
  vagrant halt "$@"
}

cmd_status() {
  need_host
  step "CKA lab status"
  printf '  %-10s %-14s %-16s %s\n' NODE STATE IP REACHABLE
  local n s ip r
  for n in $NODES; do
    s="$(vm_state "$n")"; ip="$(node_ip "$n")"; r="-"
    if [ "$s" = "running" ]; then
      if ping_ok "$ip"; then r="yes"; else r="NO (see README Troubleshooting)"; fi
    fi
    printf '  %-10s %-14s %-16s %s\n' "$n" "$s" "$ip" "$r"
  done
  echo
  info "Free RAM check: the 3 VMs need ~6 GB. Activity Monitor > Memory."
}

cmd_info() {
  step "CKA lab connection info"
  printf '  %-10s %-16s %-6s %s\n' NODE IP LINK SSH
  local n ip l
  for n in $NODES; do
    ip="$(node_ip "$n")"
    if ping_ok "$ip"; then l="UP"; else l="DOWN"; fi
    printf '  %-10s %-16s %-6s %s\n' "$n" "$ip" "$l" "vagrant ssh $n   |   ssh vagrant@$ip"
  done
  echo
}

cmd_ready() {
  need_host
  [ -f "$LIB_DIR/validate-node.sh" ] || die "missing $LIB_DIR/validate-node.sh"
  step "Validating all nodes (lib/validate-node.sh piped over stdin)"
  local n rc failed=""
  for n in $NODES; do
    if [ "$(vm_state "$n")" != "running" ]; then
      err "$n is not running"; failed="$failed $n"; continue
    fi
    vagrant ssh "$n" -c 'bash -s' < "$LIB_DIR/validate-node.sh"
    rc=$?
    [ "$rc" -ne 0 ] && failed="$failed $n"
  done
  echo
  if [ -n "$failed" ]; then
    err "FAILED on:$failed"; exit 1
  fi
  ok "All nodes passed"
}

cmd_save() {
  need_host
  local name="${1:-$DEFAULT_SNAPSHOT}" n failed=""
  step "Saving snapshot '$name' across all nodes"
  info "Pre-flight: every VM must exist, and none may already have '$name'..."
  require_all_created
  for n in $NODES; do
    if has_snapshot "$n" "$name"; then
      err "  $n already has a snapshot named '$name' (delete it first: ./lab.sh delete $name)"
      failed="$failed $n"
    fi
  done
  [ -n "$failed" ] && die "Aborted - nothing was snapshotted."
  for n in $NODES; do
    info "Snapshotting $n..."
    if vagrant snapshot save "$n" "$name"; then ok "  $n saved"; else err "  $n FAILED"; failed="$failed $n"; fi
  done
  [ -n "$failed" ] && die "Snapshot FAILED on:$failed - the lab is now inconsistent; delete '$name' and retry."
  info "Running VMs are snapshotted one after another, a few seconds apart."
  info "For a perfectly aligned cold snapshot: ./lab.sh halt, then ./lab.sh save $name, then ./lab.sh up"
  step "Done. Rewind the whole lab any time with:  ./lab.sh restore $name"
}

cmd_restore() {
  need_host
  local name="${1:-$DEFAULT_SNAPSHOT}" n failed=""
  step "Restoring snapshot '$name' on all nodes"
  info "Pre-flight: every VM and every snapshot must exist before anything changes..."
  require_all_created
  for n in $NODES; do
    if has_snapshot "$n" "$name"; then ok "  $n has '$name'"; else err "  $n has NO snapshot '$name'"; failed="$failed $n"; fi
  done
  [ -n "$failed" ] && die "Aborted - nothing was restored. Existing snapshots: ./lab.sh snapshots"
  for n in $NODES; do
    info "Restoring $n..."
    if vagrant snapshot restore "$n" "$name"; then ok "  $n restored"; else err "  $n FAILED"; failed="$failed $n"; fi
  done
  [ -n "$failed" ] && die "Restore FAILED on:$failed"
  # Inherited from the Hyper-V lab: a restore invalidated Calico's CNI token and
  # left nodes NotReady until calico-node was restarted. Same cheap heal here;
  # it is harmless if UTM restores do not need it. (UNVERIFIED on UTM.)
  if vagrant ssh control1 -c 'test -f /etc/kubernetes/admin.conf' >/dev/null 2>&1; then
    info "Cluster present: restarting calico-node to refresh CNI credentials..."
    vagrant ssh control1 -c 'sudo kubectl --kubeconfig /etc/kubernetes/admin.conf -n calico-system rollout restart ds/calico-node && sudo kubectl --kubeconfig /etc/kubernetes/admin.conf -n calico-system rollout status ds/calico-node --timeout=120s' \
      || warn "calico-node restart did not complete; check: kubectl -n calico-system get pods"
  fi
  cmd_info
}

cmd_snapshots() {
  need_host
  step "Snapshots per node"
  local n
  for n in $NODES; do
    echo "--- $n"
    vagrant snapshot list "$n" 2>&1 | sed 's/^/  /'
  done
}

cmd_delete() {
  need_host
  local name="${1:-}" n failed=""
  [ -n "$name" ] || die "usage: ./lab.sh delete <snapshot-name>"
  step "Deleting snapshot '$name' from all nodes that have it"
  confirm "This permanently removes '$name'." || die "Cancelled."
  for n in $NODES; do
    if has_snapshot "$n" "$name"; then
      if vagrant snapshot delete "$n" "$name"; then ok "  $n deleted"; else err "  $n FAILED"; failed="$failed $n"; fi
    else
      info "  $n has no '$name' (skipped)"
    fi
  done
  [ -n "$failed" ] && die "Delete FAILED on:$failed"
  return 0
}

cmd_bootstrap() {
  need_host
  [ -f "$HERE/bootstrap_cp.sh" ] || die "missing bootstrap_cp.sh"
  step "Bootstrapping the cluster (kubeadm init + Calico + worker joins)"
  info "This is the fast path. For the exam-shaped drill, run kubeadm init yourself instead."
  local n
  for n in $NODES; do
    [ "$(vm_state "$n")" = "running" ] || die "$n is not running. ./lab.sh up first."
  done
  vagrant ssh control1 -c 'bash -s' < "$HERE/bootstrap_cp.sh" || die "bootstrap_cp.sh failed on control1"
  local join
  join="$(vagrant ssh control1 -c 'sudo kubeadm token create --print-join-command' 2>/dev/null | tr -d '\r' | grep '^kubeadm join' | tail -1)"
  [ -n "$join" ] || die "could not get a join command from control1"
  for n in worker1 worker2; do
    info "Joining $n..."
    vagrant ssh "$n" -c "sudo $join" || die "join failed on $n"
  done
  step "Cluster nodes"
  vagrant ssh control1 -c 'kubectl get nodes -o wide'
}

cmd_build_m02() {
  need_host
  local pkg="${1:-$M02_PKG_DEFAULT}" minor
  minor="$(echo "$pkg" | awk -F. '{print $1"."$2}')"
  step "Building the Module 2 upgrade lab: clean v$minor cluster ($pkg), snapshot '$M02_SNAPSHOT'"
  warn "DESTRUCTIVE: destroys the current lab VMs AND every snapshot on them."
  warn "A v1.35 baseline you still need (e.g. 'm01-cluster-ready') is lost; this variant has no export step."
  confirm "Destroy and rebuild?" || die "Cancelled."
  vagrant destroy -f || die "destroy failed"
  CKA_K8S_MINOR="$minor" CKA_K8S_PKG_VERSION="$pkg" vagrant up --provider=utm || die "vagrant up failed"
  cmd_save "$M02_SNAPSHOT"
  info "Confirm the exact patch exists:  vagrant ssh control1 -c 'apt-cache madison kubeadm | head'"
}

cmd_destroy() {
  need_host
  step "Destroying the lab"
  warn "Removes all 3 VMs and every snapshot. The downloaded box is kept."
  confirm "Destroy?" || die "Cancelled."
  vagrant destroy -f
}

cmd_ssh() {
  need_host
  [ -n "${1:-}" ] || die "usage: ./lab.sh ssh <control1|worker1|worker2>"
  vagrant ssh "$@"
}

cmd_help() {
  cat <<'USAGE'
CKA lab (macOS / UTM)    usage: ./lab.sh <command> [args]

  status               node state + reachability (default when no command)
  doctor               check Vagrant, vagrant_utm plugin, UTM versions
  up                   first run: create + provision; later: start (no re-provision)
  halt [--force]       graceful shutdown of all 3 VMs
  info                 connection table (IP, UP/DOWN, ssh commands)
  ready                health-check every node (lib/validate-node.sh)
  ssh <node>           shell into a node
  bootstrap            fast path: kubeadm init + Calico + join both workers
  save [name]          snapshot all 3 VMs (default: pre-cluster)
  restore [name]       restore all 3 VMs (default: pre-cluster)
  snapshots            list snapshots per node
  delete <name>        remove a snapshot from every node
  build-m02 [pkg]      rebuild at v1.34 for the M02 upgrade demo (DESTRUCTIVE)
  destroy              remove the VMs (DESTRUCTIVE)

  --yes (anywhere)     skip 'type yes' confirmations
USAGE
}

# --- dispatch ------------------------------------------------------------------
ARGS=""
for a in "$@"; do
  if [ "$a" = "--yes" ]; then ASSUME_YES=1; else ARGS="$ARGS $a"; fi
done
# shellcheck disable=SC2086  # intentional word-splitting of simple tokens
set -- $ARGS

cmd="${1:-status}"; [ $# -gt 0 ] && shift
case "$cmd" in
  status)          cmd_status "$@" ;;
  doctor)          step "Host check"; if host_check verbose; then ok "Host looks ready"; else exit 1; fi ;;
  up|start)        cmd_up "$@" ;;
  halt|stop)       cmd_halt "$@" ;;
  info)            cmd_info "$@" ;;
  ready|validate)  cmd_ready "$@" ;;
  ssh)             cmd_ssh "$@" ;;
  bootstrap)       cmd_bootstrap "$@" ;;
  save|snapshot)   cmd_save "$@" ;;
  restore)         cmd_restore "$@" ;;
  snapshots)       cmd_snapshots "$@" ;;
  delete)          cmd_delete "$@" ;;
  build-m02)       cmd_build_m02 "$@" ;;
  destroy)         cmd_destroy "$@" ;;
  help|-h|--help)  cmd_help ;;
  *) err "unknown command: $cmd"; cmd_help; exit 2 ;;
esac