# EKS bootstrap recovery: temporary AL2023 capacity

This is the first phase of recovering an EKS 1.34 cluster whose RHEL bootstrap
managed node group is recorded as 1.36. It adds a separate, opt-in AL2023 group
and Terraform-managed taints for a subsequent evacuation phase. It does not yet
implement removal/recreation of the original group or control-plane upgrades.

The existing RHEL platform and HCP-slot AMI pins are retained. Retaining their
1.36 kubelets while the control plane catches up is an explicitly accepted
temporary version-skew risk for this recovery, not a supported steady state.

## First apply: add capacity

Use the following region configuration on the test branch (merge it into the
existing `config/<environment>/<region>.yaml`):

```yaml
regional_cluster:
  enable_bootstrap_recovery_node_group: true
  bootstrap_recovery_node_version: "1.34"
  bootstrap_node_group_taints: []

provision_mcs:
  mc01:
    enable_bootstrap_recovery_node_group: true
    bootstrap_recovery_node_version: "1.34"
    bootstrap_node_group_taints: []
```

Omit the RC or MC opt-in to test one cluster first. MC settings can also be
inherited from `management_cluster_defaults`; an explicit `false` or empty taint
list in an MC entry overrides that default. All committed environment defaults
leave recovery disabled and the original group untainted.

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

The intended Terraform plan adds exactly a recovery launch template and managed
node group per opted-in cluster. It must not replace the original bootstrap
group, its launch template or IAM role, or change the control-plane version.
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

## Following phases

The original managed group remains present in this first implementation. An
empty or tainted group still has its recorded 1.36 version, so this commit alone
does not unblock the control-plane upgrade.

Later commits must:

1. Remove only the original managed group while preserving its role and launch
   template. Rewire addon dependencies to the remaining bootstrap capacity;
   several currently reference the original group directly. Do not delete the
   last managed group using the shared node role.
2. Expose a per-cluster control-plane target through config and the pipeline;
   both roots currently use the shared EKS module's 1.34 default. Keep stage's
   revision pin in mind when promoting any recovery change.
3. Advance the control plane to 1.35, then the recovery group to 1.35. Repeat for
   1.36. Choose compatible addon versions at each step, retaining deliberate
   pins such as the metrics-server regression workaround where required.
4. Recreate the original RHEL group at control-plane 1.36, with its recovery
   taints cleared. Validate its capacity before moving workloads back.
5. Implement evacuation of the temporary group, then set its enable flag to
   `false`. The original group must be restored and healthy before removal.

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
