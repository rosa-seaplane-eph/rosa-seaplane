# EKS bootstrap recovery: temporary AL2023 capacity

This procedure recovers bootstrap capacity on an EKS 1.34 cluster whose RHEL
managed node group is recorded as 1.36. It supports separate applies to add
AL2023 capacity, taint the original group, remove/recreate the original group,
and advance control-plane and recovery-node versions independently.

The existing RHEL platform and HCP-slot AMI pins are retained. Retaining their
1.36 kubelets while the control plane catches up is an explicitly accepted
temporary version-skew risk for this recovery, not a supported steady state.

## First apply: add capacity

Use the following region configuration on the test branch (merge it into the
existing `config/<environment>/<region>.yaml`):

```yaml
regional_cluster:
  cluster_version: "1.34"
  enable_bootstrap_node_group: true
  enable_bootstrap_recovery_node_group: true
  bootstrap_recovery_node_version: "1.34"
  bootstrap_node_group_taints: []

provision_mcs:
  mc01:
    cluster_version: "1.34"
    enable_bootstrap_node_group: true
    enable_bootstrap_recovery_node_group: true
    bootstrap_recovery_node_version: "1.34"
    bootstrap_node_group_taints: []
```

Omit the RC or MC opt-in to test one cluster first. MC settings can also be
inherited from `management_cluster_defaults`; an explicit `false` or empty taint
list in an MC entry overrides that default. Global defaults retain the original
group and disable recovery. **This recovery branch's ephemeral configuration is
already targets a post-recovery upgrade:** both RC and MC target control-plane
1.37, keep the restored RHEL 1.36 group enabled without evacuation taints, and
disable recovery. This normal upgrade requires the current control planes and
all attached managed groups to have reached 1.36, and EKS 1.37 to be available
in the target region. The RHEL AMI is not changed by this control-plane step.
Override those settings with the first-apply example above when reproducing the
full transition on a new test environment. Integration and stage inherit the
non-recovery global defaults.

Regenerate with `uv run scripts/render.py` and commit the source and generated
`deploy/` files together. For a developer-managed ephemeral environment, copy
the existing `config/ephemeral/` configuration into a new `.ephemeral-env/`
directory, then merge the example into its region file. Keep the existing
ephemeral defaults. Provision/resync applies these local overrides to the
environment's managed branch; do not commit `.ephemeral-env/`.

```bash
# Push the feature branch before provisioning; the provider reads the remote ref.
make ephemeral-provision REPO=<owner>/rosa-seaplane BRANCH=feat/eks-bootstrap-recovery

# For an existing test environment using that branch and local overrides:
make ephemeral-resync ID=<environment-id>
```

With the first-apply settings above, the intended Terraform plan adds exactly a
recovery launch template and managed node group per opted-in cluster. It must
not replace the original bootstrap group, its launch template or IAM role, or
change the control-plane version. A `moved` block maps the original group's
unindexed Terraform address to `[0]`; this address change does not itself
replace the group.
Review the deployment plan against existing state; mocked tests cannot prove
this property for a live environment with drift.

The new group is named `<cluster-name>-bootstrap-recovery`. It has:

- Two `m7i.xlarge` nodes in the existing private subnets, using the same node role.
- `AL2023_x86_64_STANDARD` and an explicit, independently managed Kubernetes version.
- Its own launch template, encrypted gp3 root volume at `/dev/xvda`, and IMDSv2.
- No custom AMI ID or RHEL/CRI-O user data; EKS supplies the AL2023 bootstrap.
- Node label `seaplane.io/bootstrap-role=recovery` and no evacuation taints.

Before the next commit, verify the group is `ACTIVE`, both nodes are `Ready`,
their kubelets are 1.34, and image pulls, addons and Vector work on AL2023. The
existing Vector SELinux configuration must also work on the new nodes. This
first apply does not promise that controllers move automatically.

From the cluster's existing private-access session:

```bash
kubectl get nodes -L eks.amazonaws.com/nodegroup,seaplane.io/bootstrap-role
kubectl get pods -n karpenter -o wide
kubectl get pods -n argocd -o wide
kubectl get pods -n kube-system -o wide
kubectl get pods -n vector -o wide
```

## Subsequent apply: Terraform-managed taints

After validating replacement capacity, a separate config commit can set the
following list on `regional_cluster` or the selected `provision_mcs` entry:

```yaml
bootstrap_node_group_taints:
  - key: seaplane.io/bootstrap-recovery
    value: retiring
    effect: NO_EXECUTE
```

The values use EKS API spellings: `NO_EXECUTE`, `NO_SCHEDULE`, or
`PREFER_NO_SCHEDULE`. This affects only the original `karpenter-bootstrap`
managed group; Karpenter platform and slot NodePools are separate resources.
Remove the list (`[]`) through a later commit to remove these Terraform-managed
taints.

`NO_SCHEDULE` only stops new non-tolerating pods; it does not move existing pods.
`NO_EXECUTE` evicts non-tolerating pods, **bypassing PodDisruptionBudgets**, and can
evict replicas on both original nodes together. Pods with matching tolerations
can remain, including DaemonSets. This is not equivalent to a PDB-aware drain.
For PDB-respecting evacuation without an interactive command, a later pipeline
step would need to use the Kubernetes eviction API instead of taint eviction.

Terraform requires the recovery flag when taints are configured, but cannot
establish that the new capacity has been validated in a previous apply. Do not
enable capacity and eviction together. Confirm that EKS accepts the taint update
on the version-skewed group, both Karpenter replicas run on recovery nodes, and
ArgoCD and the hosted control planes remain healthy before proceeding. A
successful taint update is not proof of completed evacuation. Scheduling
constraints and tolerations still apply.

## Subsequent apply: remove the original managed group

An empty or tainted group still has its recorded 1.36 version. Once the recovery
group is already `ACTIVE`, its nodes are ready, and the required workloads have
moved, disable the original group in a separate config commit:

```yaml
regional_cluster:
  cluster_version: "1.34"
  enable_bootstrap_node_group: false
  enable_bootstrap_recovery_node_group: true

provision_mcs:
  mc01:
    cluster_version: "1.34"
    enable_bootstrap_node_group: false
    enable_bootstrap_recovery_node_group: true
```

Render, commit, and apply via the selected environment's pipelines. The original
groups must be removed while the control planes remain at 1.34, before adopting
this branch's current 1.35 target. Check any `.ephemeral-env/` or region-level
overrides that may take precedence over the environment defaults.

The expected plan destroys only the original
`aws_eks_node_group.karpenter_bootstrap[0]` per selected cluster. Its launch
template, shared IAM role/policies/instance profile, recovery group, and EKS
cluster must remain. The singleton-to-`[0]` state move is automatic; do not
manually remove the group from Terraform state. Configured taints are ignored
while the original group is disabled.

Addon dependencies include both node-group collections so addons can use
recovery-only capacity. Terraform rejects configuration that disables both
groups, but this is not a live-readiness check. Do not create replacement
capacity and remove the original in the same apply: the dependency graph does
not establish a verified handover. Likewise, keep the control-plane target at
1.34 until this deletion finishes. Verify the original group is actually gone
before the later control-plane upgrade apply.

## Subsequent apply: control planes to 1.35

After confirming the original managed groups have been deleted, set the
control-plane targets independently of the recovery-node targets:

```yaml
regional_cluster:
  cluster_version: "1.35"
  enable_bootstrap_node_group: false
  enable_bootstrap_recovery_node_group: true
  bootstrap_recovery_node_version: "1.34"

provision_mcs:
  mc01:
    cluster_version: "1.35"
    enable_bootstrap_node_group: false
    enable_bootstrap_recovery_node_group: true
    bootstrap_recovery_node_version: "1.34"
```

These are the earlier control-plane-only phase settings, not this branch's
current post-recovery settings. Global defaults and the integration/stage targets
remain at 1.34. The expected
plan updates the selected control planes in place and neither upgrades recovery
nodes nor recreates the original groups. Render, commit and resync as above;
keep stage's Git revision pin in mind when promoting changes to stage.

Wait for **each** control-plane update to succeed and the cluster to be `ACTIVE`
at 1.35. Verify node, addon, controller and hosted-control-plane health before
advancing the recovery-node version in a separate commit/apply. This step does
not change addon version pins; check their compatibility and update them
deliberately where necessary.

## Following phases

The sequence below describes staged recovery through cleanup. The current test
branch targets the subsequent normal control-plane upgrade to 1.37; the inactive
recovery-node version setting remains at 1.34 and does not create any nodes
while recovery is disabled.

Later commits/applies must:

1. After control-plane 1.35 is verified, set `bootstrap_recovery_node_version`
   to `"1.35"` for the selected clusters, retaining `cluster_version: "1.35"`.
   Wait for managed-group updates to complete and nodes to become ready.
2. Only then advance `cluster_version` to `"1.36"`, keeping recovery nodes at
   1.35 for that apply. Verify control-plane completion before advancing recovery
   nodes to 1.36 in another apply. Choose compatible addon versions at each step,
   retaining deliberate pins such as the metrics-server regression workaround
   where required.
3. At control-plane 1.36, restore `enable_bootstrap_node_group: true` and clear
   `bootstrap_node_group_taints: []`, keeping recovery enabled. This recreates
   the original RHEL group with the retained launch template and role. Validate
   its capacity before moving workloads back; retained `NO_EXECUTE` taints would
   otherwise evict pods from the restored nodes.
4. Once the original group is restored and healthy, set
   `enable_bootstrap_recovery_node_group: false`, keeping
   `enable_bootstrap_node_group: true` and `bootstrap_node_group_taints: []`.
   Terraform removes the temporary group and its dedicated launch template,
   retaining the original group and shared node-role access. EKS attempts to
   drain nodes during managed-group deletion, but that drain is bounded and
   can end in forced termination. If strict PDB-respecting evacuation is
   required, complete an explicit eviction-based drain before this apply.

Use separate commits/applies and observed readiness between phases. Taints
manage scheduling; they do not change kubelet versions or bypass EKS's
managed-node-group version checks.

## Local checks

```bash
uv run scripts/test_render.py
terraform -chdir=terraform/modules/eks-cluster init -backend=false
terraform -chdir=terraform/modules/eks-cluster validate
terraform -chdir=terraform/modules/eks-cluster test
make pre-push
```

The Terraform tests use mocked AWS providers and `command = plan`; they do not
create cloud resources. A real plan and the staged cluster rehearsal are still
needed to validate the existing-state migration.
