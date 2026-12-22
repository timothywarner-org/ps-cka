# CKA Lab - macOS + UTM

The Hyper-V lab one folder up, rebuilt for a Mac. Same three nodes
(`control1` / `worker1` / `worker2` at `192.168.50.10` / `.11` / `.12`), same pinned
Kubernetes v1.35, same prereq provisioner, same "stops before `kubeadm init`" design.
The Hyper-V lab is untouched: Courses 2 to 4 were recorded on it.

> **Status: verified end to end on one Apple Silicon Mac** (22 of 22 self-test checks). Intel Macs and
> a few commands are untested.
> Read the [verification ledger](#verification-ledger) before relying on it for a recording.

---

## Prerequisites

- A Mac, Apple Silicon or Intel. The Bento box has both arm64 and amd64 UTM builds
  and Vagrant picks the one that matches your CPU.
- About 6 GB of free RAM and 30 GB of disk for the 3 VMs.
- [UTM](https://mac.getutm.app) **5.0.6 or newer** (5.0.4 added the subnet API this lab
  uses, 5.0.6 added native snapshots).
- [Vagrant](https://developer.hashicorp.com/vagrant/install) 2.4 or newer.
- The `vagrant_utm` plugin, pinned to **0.2.1**.

```bash
brew install --cask utm vagrant
```

### Install the plugin (pinned, checksum-verified)

`vagrant_utm` and the `bento/ubuntu-22.04` box are third-party (naveenrajm7 and
Progress Chef). Install the exact release and check the digest GitHub published for it
instead of `vagrant plugin install vagrant_utm`, which would float to whatever is latest:

```bash
curl -fsSL -o /tmp/vagrant_utm-0.2.1.gem \
  https://github.com/naveenrajm7/vagrant_utm/releases/download/v0.2.1/vagrant_utm-0.2.1.gem
shasum -a 256 /tmp/vagrant_utm-0.2.1.gem
# must print: e619bc047e147fbfae5c0368ead23acb6131530b56b07e4eec3af5d1e613e0d5
vagrant plugin install /tmp/vagrant_utm-0.2.1.gem
```

Then:

```bash
cd src/cka-lab/utm
./lab.sh doctor
```

---

## Quickstart

```bash
cd src/cka-lab/utm
./lab.sh up          # first run: downloads the box, creates + provisions 3 VMs (~15+ min)
./lab.sh ready       # health-check every node
./lab.sh save        # snapshot the clean "pre-cluster" baseline
vagrant ssh control1 # your canvas - kubeadm init is on you
./lab.sh restore     # rewind all 3 nodes together
./lab.sh halt        # graceful shutdown
```

Check everything in one go with `./lab.sh test --bootstrap` (about 25 minutes; it restarts the VMs and
removes its own snapshot). Start over without rebuilding the VMs with `./lab.sh reset`.

Fast path if you just need a working cluster: `./lab.sh bootstrap` runs `kubeadm init`,
installs Calico v3.29.1 via the Tigera operator (pod CIDR `192.168.0.0/16`, as in
Course 2 Module 3) and joins both workers.

Bare `./lab.sh` prints status and changes nothing.

### Command map

| Hyper-V (PowerShell) | UTM (`./lab.sh`) |
|---|---|
| `Start-CkaLab.ps1` | `up` |
| `Stop-CkaLab.ps1` | `halt` |
| `Get-CkaLabStatus.ps1` | `status` |
| `Get-CkaConnectionInfo.ps1` | `info` |
| `Test-CkaLabReady.ps1` | `ready` (same `lib/validate-node.sh`, piped over stdin) |
| `Save-CkaSnapshot.ps1 <name>` | `save [name]` |
| `Restore-CkaSnapshot.ps1 <name>` | `restore [name]` |
| `Get-CkaSnapshot.ps1` | `snapshots` |
| `Remove-CkaSnapshot.ps1` | `delete <name>` |
| `Build-M02UpgradeLab.ps1` | `build-m02 [pkg]`: destroys the lab, rebuilds at v1.34, runs `bootstrap`, checks all 3 nodes are v1.34, then snapshots `m02-pre-upgrade` (no `-ExportBaseline` equivalent) |
| `create-nat-switch.ps1`, `Repair-CkaNatSwitch.ps1` | not needed, see Networking |
| `Initialize-C04M0*Lab.ps1` (staging half only) | `stage <module-folder>` |
| (new) | `doctor`, `bootstrap`, `reset`, `ssh`, `destroy`, `test [--bootstrap]`, `test --pods` |

`save` and `restore` are all-or-nothing: every VM (and, for restore, every snapshot) is
checked before anything changes.

---

## Networking: what is different from Hyper-V

A UTM box has two NICs, per the `vagrant_utm` box spec:

| NIC | Mode | Role here |
|---|---|---|
| `eth0` (index 0) | Shared Network (vmnet) | **Cluster NIC only.** Static `192.168.50.x/24`. Node-to-node and Mac-to-node traffic. No default route. |
| `eth1` (index 1) | Emulated VLAN (slirp, `10.0.2.15`) | **Internet and Vagrant SSH.** DHCP, owns the default route (QEMU's NAT). |

Why: on UTM 5.0.9 the Mac does not NAT traffic from the pinned shared subnet, so a guest
default route through it cannot reach the internet (apt timed out; verified with ping and
curl). QEMU's own NAT on `eth1` works, so it carries internet traffic.

Consequences worth knowing:

- The `Vagrantfile` pins the shared network to `192.168.50.0/24` (DHCP pool `.100` to
  `.200`, clear of the node IPs). The Mac's side (`bridge100`) takes the DHCP start
  address, `192.168.50.100`. Observed on UTM 5.0.9.
- `eth1` is `10.0.2.15` on every node, and it holds the default route. Anything that picks
  an IP from the default route picks the wrong one. The lab therefore sets
  `--node-ip` for kubelet (`/etc/default/kubelet`), passes `--apiserver-advertise-address`
  to kubeadm, and pins Calico's address detection to `192.168.50.0/24`
  (`bootstrap_cp.sh`). **If you bootstrap by hand, do the same**, or nodes will register as
  `10.0.2.15` and pod traffic between nodes will fail.
- No synced folder. Scripts go over SSH stdin, the same approach the validator already used.

---

## Using the course files on a Mac

The module scripts (`*.demo.sh`, `lab.sh`, `commands.sh`, manifests) run **on the node**, so
they do not care which hypervisor is underneath. The differences that do matter:

- **Get a module onto control1:** `./lab.sh stage course-04-rbac-admission/m01-rbac-fundamentals`
  copies the folder to `~/m01` (and Course 4's `setup-contexts.sh` to `~`), then checks the file
  count and that every `.sh` is executable. This replaces the staging step of the
  `Initialize-C04M0*Lab.ps1` scripts. It does **not** reproduce their fact gate.
- **Shell in with `vagrant ssh control1`.** The runbooks say `ssh vagrant@192.168.50.10` with
  password `vagrant`; on UTM the box's SSH key is replaced at first boot, and password login has
  not been tested.
- **CPU architecture.** Apple Silicon nodes are arm64. Course 3 M01 downloads `etcdctl`; the runbook
  now picks the right build with `dpkg --print-architecture`. Images used by the manifests
  (`nginx`, `busybox`) are multi-arch. The `globo-shop` image is built multi-arch by CI from this
  change onward; until that workflow has run on `main`, build it locally instead:
  `NODE_HOSTS="192.168.50.10 192.168.50.11 192.168.50.12" exercise-files/shared/apps/globo-shop/load-image.sh`
  (the script falls back to a local `docker build` and side-load when the nodes cannot pull).
- **Hand-bootstrapped clusters need `--node-ip`.** See Networking above.

---

## Not ported yet

These call Hyper-V cmdlets (`Get-VM`, `Checkpoint-VM`, ...) and will not run as-is, even under
PowerShell 7 on macOS:

- `Initialize-C04M01Lab.ps1`, `Initialize-C04M02Lab.ps1`, `Initialize-C04M03Lab.ps1`:
  staging is covered by `./lab.sh stage`; the live-cluster **fact gate** and the clean-frame scrub are not.
- `Invoke-M02Upgrade.ps1`, `Invoke-M03Lab.ps1`, `Invoke-KubeletFlagRepair.ps1`: the on-rails demo drivers.
  `./lab.sh build-m02` and `./lab.sh stage` cover the plumbing under them, not the phase-by-phase narration.
- `../../../scripts/c02-vagrant.ps1`, `c02-snapshots.ps1`: cheat sheets, still useful to read; swap `hyperv` for `utm`.

---

## Troubleshooting

| Symptom | Likely cause | What to do |
|---|---|---|
| Provision fails with "no internet via eth1" | QEMU NAT NIC not working | `vagrant ssh <node> -c "ip route; ip -4 addr"`; `eth1` should hold 10.0.2.15 and the default route. Check VPN/firewall software on the Mac. |
| Provision fails with "Expected 2 NICs" | Box layout differs from the spec | `vagrant ssh <node> -c "ip -o link"` and report what you see. |
| `./lab.sh status` shows `NO` under REACHABLE | VM up, shared NIC not answering | `./lab.sh ready`; check macOS firewall and any VPN that grabs `192.168.50.0/24`. |
| Nodes `NotReady` after `restore` | Stale CNI credentials | `restore` already restarts `calico-node`; if it warned, run `kubectl -n calico-system rollout restart ds/calico-node`. |
| `kubelet` crashloops before init | Normal until `kubeadm init` | Ignore it. |

---

## Verification ledger

Tested once, on one machine: Apple Silicon Mac, UTM 5.0.9, Vagrant 2.4.9, `vagrant_utm` 0.2.1,
box `bento/ubuntu-22.04` 202510.26.0 (arm64). Intel Macs (amd64 box) have **not** been tried.

**Verified on that Mac (`./lab.sh test --bootstrap`, 22 of 22 checks):**

- Fresh `./lab.sh up`: box import, boot, three nodes provisioned (static IP, containerd,
  Kubernetes 1.35.0-1.1 packages, `--node-ip` pin).
- The two-NIC network: the Shared network pins to `192.168.50.0/24`, the Mac sits at
  `192.168.50.100`, nodes reach each other and the Mac reaches them, internet works through
  the slirp NIC. Vmnet NAT does **not** forward internet traffic on the pinned subnet.
- `ready` on all nodes, `save` and `restore` (including a file written after the save being
  gone after the restore), `halt` then `up`, and the network surviving the reboot.
- `bootstrap`: `kubeadm init`, Calico v3.29.1 via the Tigera operator, both joins, all nodes
  Ready with InternalIP `192.168.50.x` (not the slirp `10.0.2.15`), `calico-node` rolled out
  on every node, and an nginx pod on one worker reached from a pod on the other.
- A `restore` back to the pre-cluster snapshot removes the cluster; no snapshots are left
  behind by the test.
- `reset`: removes the cluster on all three nodes and verifies it (no `admin.conf`, no etcd
  data, no CNI config files). Its first version failed its own check on containerd's empty
  `/etc/cni/net.d`; the corrected one passed.
- `stage course-04-rbac-admission/m01-rbac-fundamentals`: 10 files copied to `~/m01` plus
  `~/setup-contexts.sh`, file count and executable bits checked on the node. The demo scripts
  themselves were not run from there.

**Checked statically only (shellcheck, `bash -n`, Ruby parse, rendered provisioners):**
`build-m02`: ran on a real Mac, all three nodes came up v1.34.6 and `m02-pre-upgrade` was saved. (It
now also builds the cluster, which the Hyper-V `Build-M02UpgradeLab.ps1` does not despite its
comment.) That run showed `kubeadm init` choosing control plane v1.34.13 under 1.34.6 kubelets;
`bootstrap_cp.sh` now pins `--kubernetes-version` to the installed kubeadm. The pin has not been
re-run. Its default pin `1.34.6-1.1` was checked against the
`pkgs.k8s.io` package index and exists for arm64 (as does `1.35.0-1.1`). (`delete` on a partial snapshot set was run once, successfully, by hand.)

**Not tested:**

1. Intel Macs and any UTM or Vagrant version other than the ones above.
2. `ssh vagrant@192.168.50.10` with password `vagrant`, which the course runbooks use.
   `vagrant ssh` is the verified path.
3. The multi-arch `globo-shop` image workflow (runs in CI on the first push to `main`).
4. The Hyper-V lab after the `validate-node.sh` change. The change is small and the same
   script is used by both, but it was not run on Windows.
5. Whether a UTM restore needs the `calico-node` restart `restore` performs (carried over
   from Hyper-V; harmless if not).

**Known quirks:**

- UTM occasionally refuses a start right after a stop or restore ("VM configuration may
  still be saving"). `up` and `restore` wait and retry; this was seen once and has not
  recurred since.
- Pod CIDR `192.168.0.0/16` overlaps the node subnet `192.168.50.0/24`. Inherited from the
  recorded Hyper-V lab and left unchanged. Pods landed in separate blocks in testing.
- If your shell exports `VAGRANT_VAGRANTFILE` (or similar), plain `vagrant` commands can miss
  this Vagrantfile; `./lab.sh` sets its own.
