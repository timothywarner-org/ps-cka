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
  # vagrant_utm reports a booted VM as "started"; the rest of this script (and
  # the README) says "running", so normalize once, here.
  [ "$s" = "started" ] && s="running"
  echo "${s:-unknown}"
}

ping_ok() { ping -c 1 -t 2 "$1" >/dev/null 2>&1; } # macOS: -t = timeout seconds

has_snapshot() { # has_snapshot node name
  vagrant snapshot list "$1" 2>/dev/null \
    | sed -e 's/^==> [^:]*: //' -e 's/[[:space:]]*$//' \
    | grep -Fx -- "$2" >/dev/null
}

wait_all_stopped() { # wait until no VM reports running, then let UTM settle
  local i n busy
  for i in $(seq 1 45); do
    busy=0
    for n in $NODES; do [ "$(vm_state "$n")" = "running" ] && busy=1; done
    [ "$busy" = "0" ] && { sleep 8; return 0; }
    sleep 2
  done
  warn "some VMs still report running after 90s"
  return 1
}

# UTM sometimes refuses a start right after a stop or restore ("VM configuration
# may still be saving", OSStatus -2700). Retry the same vagrant command a few times.
retry_vagrant() { # retry_vagrant <attempts> <delay> vagrant args...
  local tries="$1" delay="$2" i rc=1; shift 2
  for i in $(seq 1 "$tries"); do
    "$@" && return 0
    rc=$?
    [ "$i" -lt "$tries" ] && { warn "attempt $i/$tries failed; UTM may still be settling. Retrying in ${delay}s"; sleep "$delay"; }
  done
  return "$rc"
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
    retry_vagrant 2 20 vagrant up --provider=utm || die "vagrant up failed"
  else
    step "Starting CKA lab VMs (no re-provision)"
    retry_vagrant 3 20 vagrant up --no-provision --provider=utm || die "vagrant up failed"
  fi
  cmd_info
}

cmd_halt() {
  need_host
  step "Halting CKA lab VMs"
  vagrant halt "$@" || return 1
  wait_all_stopped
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
    # SSH answers before boot finishes (modules, netplan). Wait for systemd to settle,
    # otherwise a validator run right after 'up' reports false failures.
    vagrant ssh "$n" -c 'timeout 120 sudo systemctl is-system-running --wait >/dev/null 2>&1; true' >/dev/null 2>&1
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
    if retry_vagrant 2 20 vagrant snapshot restore "$n" "$name"; then ok "  $n restored"; else err "  $n FAILED"; failed="$failed $n"; fi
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

cmd_reset() {
  need_host
  step "Resetting the Kubernetes cluster on all nodes (kubeadm reset)"
  warn "Removes the cluster, its etcd data and the CNI config on every node. VMs and snapshots are kept."
  confirm "Reset the cluster?" || die "Cancelled."
  local n failed="" out
  for n in $NODES; do
    if [ "$(vm_state "$n")" != "running" ]; then err "$n is not running"; failed="$failed $n"; continue; fi
    info "Resetting $n..."
    out="$(vagrant ssh "$n" -c 'bash -s' 2>&1 <<'REMOTE' | tr -d '\r'
sudo kubeadm reset -f >/dev/null 2>&1 || true
sudo systemctl stop kubelet >/dev/null 2>&1 || true
sudo rm -rf /etc/cni/net.d /var/lib/cni /var/lib/calico /var/lib/etcd /etc/kubernetes "$HOME/.kube"
for t in "" "-t nat" "-t mangle"; do sudo iptables $t -F 2>/dev/null; sudo iptables $t -X 2>/dev/null; done
sudo ip link delete vxlan.calico >/dev/null 2>&1 || true
sudo systemctl restart containerd >/dev/null 2>&1
# containerd recreates an EMPTY /etc/cni/net.d on start; what matters is no CNI config files.
echo "admin.conf:  $(test -f /etc/kubernetes/admin.conf && echo present || echo absent)"
echo "etcd data:   $(test -e /var/lib/etcd/member && echo present || echo absent)"
echo "cni confs:   $(ls -A /etc/cni/net.d 2>/dev/null | wc -l | tr -d ' ')"
if [ ! -f /etc/kubernetes/admin.conf ] && [ ! -e /var/lib/etcd/member ] && [ -z "$(ls -A /etc/cni/net.d 2>/dev/null)" ]; then echo RESET_OK; fi
REMOTE
)"
    if printf '%s\n' "$out" | grep -x RESET_OK >/dev/null; then ok "  $n reset"
    else err "  $n reset FAILED"; printf '%s\n' "$out" | tail -8 | sed 's/^/        /' >&2; failed="$failed $n"; fi
  done
  [ -n "$failed" ] && die "Reset FAILED on:$failed"
  info "Cluster removed. Any leftover pod interfaces clear on the next reboot (./lab.sh halt && ./lab.sh up)."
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
  step "Waiting for all nodes to be Ready and Calico to roll out on every node"
  vagrant ssh control1 -c 'kubectl wait --for=condition=Ready node --all --timeout=240s' \
    || warn "not all nodes Ready within 240s; check: kubectl get nodes, kubectl -n calico-system get pods"
  # Nodes turn Ready as soon as the kubelet is up, BEFORE calico-node is ready on the
  # workers (they joined after bootstrap_cp.sh's own rollout wait). Wait again here,
  # now that all three exist, or the first pods on a worker cannot reach other nodes.
  vagrant ssh control1 -c 'kubectl -n calico-system rollout status ds/calico-node --timeout=240s' \
    || warn "calico-node not ready on every node yet; check: kubectl -n calico-system get pods -o wide"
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
  CKA_K8S_MINOR="$minor" CKA_K8S_PKG_VERSION="$pkg" retry_vagrant 2 20 vagrant up --provider=utm || die "vagrant up failed"
  # The upgrade demo restores this snapshot and expects a RUNNING v$minor cluster, so
  # build it now. (The Hyper-V Build-M02UpgradeLab.ps1 only runs vagrant up and does not.)
  cmd_bootstrap
  step "Checking the cluster really is v$minor before snapshotting"
  local vers
  vers="$(vagrant ssh control1 -c "kubectl get nodes -o jsonpath='{range .items[*]}{.status.nodeInfo.kubeletVersion}{\"\\n\"}{end}'" 2>/dev/null | tr -d '\r' | grep -v '^$')"
  info "kubelet versions: $(printf '%s' "$vers" | tr '\n' ' ')"
  [ "$(printf '%s\n' "$vers" | grep -c "^v$minor\.")" = "3" ] || die "not all 3 nodes are v$minor.x; NOT snapshotting. Check: kubectl get nodes"
  cmd_save "$M02_SNAPSHOT"
  info "Re-record any time:  ./lab.sh restore $M02_SNAPSHOT"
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

cmd_stage() {
  need_host
  local src="${1:-}" dir dest base root="$HERE/../../../exercise-files"
  [ -n "$src" ] || die "usage: ./lab.sh stage <module-folder> [remote-dir]   e.g. ./lab.sh stage course-04-rbac-admission/m01-rbac-fundamentals"
  if [ -d "$src" ]; then dir="$(cd "$src" && pwd)"
  elif [ -d "$root/$src" ]; then dir="$(cd "$root/$src" && pwd)"
  else die "not found (tried '$src' and '$root/$src')"; fi
  base="$(basename "$dir")"
  # m01-rbac-fundamentals -> ~/m01 (the convention the Course 4 runbooks use)
  dest="${2:-$(echo "$base" | sed -E 's/^(m[0-9]+).*/\1/')}"
  case "$dest" in /*) ;; *) dest="/home/vagrant/$dest" ;; esac
  case "$dest" in
    /home/vagrant/*) ;;
    *) die "remote dir must be under /home/vagrant (got $dest)" ;;
  esac
  case "$dest" in *..*|/home/vagrant/) die "unsafe remote dir: $dest" ;; esac
  [ "$(vm_state control1)" = "running" ] || die "control1 is not running. ./lab.sh up first."

  step "Staging $base -> control1:$dest"
  local n_local
  n_local="$(find "$dir" -type f ! -name '.DS_Store' ! -name '._*' | wc -l | tr -d ' ')"
  # COPYFILE_DISABLE stops macOS tar adding ._* AppleDouble files. Clear the
  # CONTENTS of dest, never the directory itself (an ssh session may sit in it).
  COPYFILE_DISABLE=1 tar -C "$dir" --exclude='.DS_Store' --exclude='._*' -cf - . \
    | vagrant ssh control1 -c "mkdir -p '$dest' && find '$dest' -mindepth 1 -delete && tar -xf - -C '$dest' && find '$dest' -name '*.sh' -exec chmod +x {} +" \
    || die "transfer failed"
  # Course-level helper (e.g. Course 4 setup-contexts.sh) goes to the home dir.
  if [ -f "$dir/../setup-contexts.sh" ]; then
    vagrant ssh control1 -c "cat > /home/vagrant/setup-contexts.sh && chmod +x /home/vagrant/setup-contexts.sh" < "$dir/../setup-contexts.sh" \
      || die "could not stage setup-contexts.sh"
    ok "staged ~/setup-contexts.sh"
  fi
  # Verify, do not assume: file count and executable bit.
  local n_remote n_noexec
  n_remote="$(vagrant ssh control1 -c "find '$dest' -type f | wc -l" 2>/dev/null | tr -d '\r ')"
  n_noexec="$(vagrant ssh control1 -c "find '$dest' -name '*.sh' ! -perm -u+x | wc -l" 2>/dev/null | tr -d '\r ')"
  [ "$n_remote" = "$n_local" ] || die "file count mismatch: local $n_local, remote ${n_remote:-?}"
  [ "$n_noexec" = "0" ] || die "$n_noexec .sh file(s) are not executable on the node"
  ok "$n_remote file(s) staged in $dest, all .sh executable"
  info "Next:  vagrant ssh control1   then   cd $dest"
}

# --- end-to-end self test ------------------------------------------------------
T_PASS=0; T_FAIL=0
check() { # check "name" cmd args...   (runs in a subshell so die/exit cannot kill the run)
  local name="$1" out rc; shift
  out="$( ( "$@" ) 2>&1 )"; rc=$?
  if [ "$rc" -eq 0 ]; then ok "PASS  $name"; T_PASS=$((T_PASS + 1))
  else
    err "FAIL  $name"; printf '%s\n' "$out" | tail -12 | sed 's/^/          /' >&2
    if [ -s "$SELFTEST_ERR" ]; then echo "          --- ssh stderr:" >&2; tail -6 "$SELFTEST_ERR" | sed 's/^/          /' >&2; fi
    T_FAIL=$((T_FAIL + 1))
  fi
  return 0
}
SELFTEST_ERR="${TMPDIR:-/tmp}/cka-selftest.err"
# vagrant ssh -c allocates a pty, which turns every line ending into \r\n; strip the
# CR or exact-line matches (grep -x) can never succeed.
nssh() { local n="$1"; shift; vagrant ssh "$n" -c "$*" 2>>"$SELFTEST_ERR" | tr -d '\r'; }

t_all_running() { local n s; for n in $NODES; do s="$(vm_state "$n")"; [ "$s" = "running" ] || { echo "$n state is '$s' (expected running)"; return 1; }; done; }
t_ready() { # on failure, surface the failing checks (the tail alone hides them)
  local o rc; o="$(cmd_ready 2>&1)"; rc=$?
  [ "$rc" -ne 0 ] && printf '%s\n' "$o" | grep -E '\[FAIL\]|\[ERROR\]'
  return "$rc"
}
t_host_ping()   { local n; for n in $NODES; do ping_ok "$(node_ip "$n")" || { echo "Mac cannot reach $n $(node_ip "$n")"; return 1; }; done; }
t_net() { # cluster IP on the shared NIC, internet via the slirp NIC, kubelet node-ip pinned
  local n="$1" ip; ip="$(node_ip "$n")"
  nssh "$n" "ip -4 -o addr show | grep -q ' $ip/24' && ip -4 route show default | grep -q 'via 10.0.2.2' && ping -c 1 -W 3 1.1.1.1 >/dev/null && getent hosts ports.ubuntu.com >/dev/null && grep -q 'node-ip=$ip' /etc/default/kubelet && echo NET_OK" | grep -x NET_OK >/dev/null
}
t_peers() { nssh control1 "ping -c 1 -W 3 192.168.50.11 >/dev/null && ping -c 1 -W 3 192.168.50.12 >/dev/null && echo PEERS_OK" | grep -x PEERS_OK >/dev/null; }
t_marker_make() { nssh control1 "touch /tmp/cka-selftest-marker && test -e /tmp/cka-selftest-marker && echo PRESENT" | grep -x PRESENT >/dev/null; }
t_marker_gone() { nssh control1 "test ! -e /tmp/cka-selftest-marker && echo GONE" | grep -x GONE >/dev/null; }
t_save()    { cmd_save "$1"; }
t_restore() { cmd_restore "$1"; }
t_reboot()  { cmd_halt && cmd_up; }
t_clean()   { nssh control1 "test ! -f /etc/kubernetes/admin.conf && echo CLEAN" | grep -x CLEAN >/dev/null; }
t_boot()    { cmd_bootstrap; }
t_nodes_ready() {
  nssh control1 "kubectl wait --for=condition=Ready node --all --timeout=240s >/dev/null && kubectl get nodes --no-headers | grep -c ' Ready' " | grep -x 3 >/dev/null
}
t_internal_ips() { # all three nodes must report a 192.168.50.x InternalIP (not the slirp 10.0.2.15)
  nssh control1 "kubectl get nodes -o jsonpath='{range .items[*]}{.status.addresses[?(@.type==\"InternalIP\")].address}{\"\\n\"}{end}' | grep -c '^192\\.168\\.50\\.'" | grep -x 3 >/dev/null
}
t_calico() { nssh control1 "kubectl -n calico-system rollout status ds/calico-node --timeout=180s >/dev/null && echo CALICO_OK" | grep -x CALICO_OK >/dev/null; }
t_pod_to_pod_ok() { local o; o="$(t_pod_to_pod)"; printf '%s\n' "$o"; printf '%s\n' "$o" | grep -x POD_OK >/dev/null; }
t_pod_to_pod() { # nginx on worker1, busybox on worker2 fetches it: cross-node pod traffic
  vagrant ssh control1 -c 'bash -s' 2>>"$SELFTEST_ERR" <<'REMOTE' | tr -d '\r'
fail() {
  echo "--- pods"; kubectl get pods -o wide
  echo "--- web events"; kubectl describe pod web 2>&1 | tail -8
  echo "--- probe"; kubectl logs probe 2>&1 | tail -5; kubectl describe pod probe 2>&1 | tail -6
  echo "--- calico"; kubectl -n calico-system get pods -o wide; kubectl get ippool -o jsonpath='{range .items[*]}{.spec.cidr} encap={.spec.ipipMode}/{.spec.vxlanMode}{"\n"}{end}'
  kubectl delete pod web probe --ignore-not-found --wait=false >/dev/null 2>&1
  echo "POD TEST FAILED: $1"
  exit 1
}
kubectl delete pod web probe --ignore-not-found --wait=true --timeout=60s >/dev/null 2>&1
kubectl run web --image=nginx:1.27 --restart=Never --overrides='{"spec":{"nodeName":"worker1"}}' >/dev/null || fail "create web"
kubectl wait --for=condition=Ready pod/web --timeout=240s >/dev/null || fail "web never Ready (image pull?)"
IP=$(kubectl get pod web -o jsonpath='{.status.podIP}')
echo "web pod IP: $IP"
kubectl run probe --image=busybox:1.36 --restart=Never --overrides='{"spec":{"nodeName":"worker2"}}' --command -- wget -qO- -T 8 "http://$IP" >/dev/null || fail "create probe"
kubectl wait --for=jsonpath='{.status.phase}'=Succeeded pod/probe --timeout=240s >/dev/null || fail "probe did not succeed (traffic blocked or image pull?)"
kubectl logs probe | grep -q 'Welcome to nginx' || fail "probe ran but got no nginx page"
kubectl delete pod web probe --ignore-not-found --wait=false >/dev/null
echo POD_OK
REMOTE
}
cmd_test() {
  need_host
  local with_boot=0 base="selftest-$(date +%s)" n
  [ "${1:-}" = "--bootstrap" ] && with_boot=1
  if [ "${1:-}" = "--pods" ]; then
    step "Pod-to-pod check only (needs a bootstrapped cluster)"
    : > "$SELFTEST_ERR"
    check "cross-node pod-to-pod traffic" t_pod_to_pod_ok
    [ "$T_FAIL" -eq 0 ] || exit 1
    ok "Pod traffic works"; return 0
  fi
  : > "$SELFTEST_ERR"
  step "End-to-end self test (this stops and restarts the VMs; ~15-25 min$( [ "$with_boot" = 1 ] && echo ', +10 with --bootstrap'))"
  info "Run it on a lab you do not mind rewinding. Snapshot used: $base (removed at the end)."
  [ "$(vm_state control1)" = "not_created" ] && die "No lab yet. ./lab.sh up first."

  if [ "$with_boot" = 1 ] && [ "$(nssh control1 'test -f /etc/kubernetes/admin.conf && echo YES' | head -1)" = "YES" ]; then
    warn "A cluster already exists on this lab. The test needs a clean starting point."
    confirm "Run kubeadm reset on all nodes first?" || die "Cancelled. Reset it yourself with ./lab.sh reset, or rebuild: ./lab.sh destroy && ./lab.sh up"
    ASSUME_YES=1 cmd_reset || die "reset failed"
  fi
  check "all three VMs running"                      t_all_running
  check "validator passes on every node (./lab.sh ready)" t_ready
  check "Mac can reach all three node IPs"           t_host_ping
  for n in $NODES; do check "$n: static IP + internet via slirp + kubelet node-ip" t_net "$n"; done
  check "control1 reaches worker1 and worker2 over the shared net" t_peers

  check "snapshot: save '$base' on all nodes"        t_save "$base"
  check "snapshot: marker file created after save"   t_marker_make
  check "snapshot: restore '$base' on all nodes"     t_restore "$base"
  check "snapshot: marker is gone after restore"     t_marker_gone

  check "reboot: halt then up (no re-provision)"     t_reboot
  if ! ( t_all_running >/dev/null 2>&1 ); then
    err "The lab is not running after the reboot step; skipping the remaining checks (they would only cascade)."
    info "Recover with:  ./lab.sh up   (or vagrant halt --force <node>, wait 10s, vagrant up <node> --no-provision)"
    info "A leftover snapshot '$base' may exist; remove with: ./lab.sh delete $base"
    step "Self test result: $T_PASS passed, $T_FAIL failed (aborted early)"
    exit 1
  fi
  for n in $NODES; do check "$n: network still correct after reboot" t_net "$n"; done

  if [ "$with_boot" = 1 ]; then
    check "bootstrap: kubeadm init + Calico + joins" t_boot
    check "bootstrap: all 3 nodes Ready"             t_nodes_ready
    check "bootstrap: InternalIP is 192.168.50.x on all 3 nodes (not 10.0.2.15)" t_internal_ips
    check "bootstrap: calico-node rolled out"        t_calico
    check "bootstrap: cross-node pod-to-pod traffic" t_pod_to_pod_ok
    check "restore to pre-bootstrap snapshot"        t_restore "$base"
    check "restore: cluster is gone (no admin.conf)" t_clean
  fi

  # Always remove our snapshot, pass or fail.
  ASSUME_YES=1 cmd_delete "$base" >/dev/null 2>&1 || warn "could not delete snapshot '$base'; remove it with: ./lab.sh delete $base"

  step "Self test result: $T_PASS passed, $T_FAIL failed"
  [ "$T_FAIL" -eq 0 ] || exit 1
  ok "Everything checked passed"
  [ "$with_boot" = 1 ] || info "Not exercised: kubeadm/Calico/pods. Re-run with:  ./lab.sh test --bootstrap"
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
  reset                remove the Kubernetes cluster (kubeadm reset) on all nodes, keep the VMs
  stage <module> [dir] copy an exercise-files module to control1 (default ~/mNN)
  test [--bootstrap]   end-to-end self test (snapshot, reboot, optionally a full cluster)
  test --pods          only the cross-node pod traffic check (cluster must exist)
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
  reset)           cmd_reset "$@" ;;
  stage)           cmd_stage "$@" ;;
  test|selftest)   cmd_test "$@" ;;
  save|snapshot)   cmd_save "$@" ;;
  restore)         cmd_restore "$@" ;;
  snapshots)       cmd_snapshots "$@" ;;
  delete)          cmd_delete "$@" ;;
  build-m02)       cmd_build_m02 "$@" ;;
  destroy)         cmd_destroy "$@" ;;
  help|-h|--help)  cmd_help ;;
  *) err "unknown command: $cmd"; cmd_help; exit 2 ;;
esac