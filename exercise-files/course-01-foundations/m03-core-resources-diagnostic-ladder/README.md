# Course 1, M03 -- Core Resources and the Diagnostic Ladder

[Course 1 overview](../README.md)  |  [Skill path home](../../../README.md)

**CKA domain:** Cross-domain  

**Exam objectives:** Pods, ReplicaSets, Deployments, Services, EndpointSlices; the get > describe > logs > events diagnostic ladder.

---

## What's in this folder

| File | What it is |
| --- | --- |
| [`m03-core-resources-diagnostic-ladder-slides.pdf`](m03-core-resources-diagnostic-ladder-slides.pdf) | Slide deck (PDF) for this module. |
| [`../../../dev/m03-demo-runbook.md`](../../../dev/m03-demo-runbook.md) | Recording runbook: pre-flight, click path, and timed demos. |

Every manifest here is built to run on a standard cluster (1 control-plane + 2 workers) at Kubernetes **v1.35**, the exam topology.

---

## Spin up a lab

Practice every demo on your own cluster. The lab environment lives in [`src/cka-lab/`](../../../src/cka-lab/) with the exam-shaped lab:

- **Hyper-V + Vagrant:** three real Ubuntu VMs (`control1`, `worker1`, `worker2`) running kubeadm-built Kubernetes v1.35 with Calico, for node-level break/fix drills.
- Bring it up with `Start-CkaLab.ps1`, check it with `Get-CkaLabStatus.ps1`, and snapshot before risky steps with `Save-CkaSnapshot.ps1`.
- **On a Mac (Apple Silicon or Intel):** use the [UTM lab](../../../src/cka-lab/utm/README.md) instead. `./lab.sh up`, `./lab.sh save`, `./lab.sh restore` replace the PowerShell commands above.
