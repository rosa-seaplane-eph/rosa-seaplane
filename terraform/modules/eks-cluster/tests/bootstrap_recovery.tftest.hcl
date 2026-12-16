mock_provider "aws" {
  override_during = plan

  mock_data "aws_caller_identity" {
    defaults = { account_id = "111111111111" }
  }
  mock_data "aws_partition" {
    defaults = { partition = "aws", dns_suffix = "amazonaws.com" }
  }
  mock_data "aws_region" {
    defaults = { region = "us-east-1" }
  }
  mock_resource "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::111111111111:role/other-role" }
  }
  mock_resource "aws_eks_cluster" {
    defaults = {
      arn                       = "arn:aws:eks:us-east-1:111111111111:cluster/recovery-test"
      endpoint                  = "https://test.eks.amazonaws.com"
      certificate_authority     = [{ data = "dGVzdA==" }]
      kubernetes_network_config = [{ service_ipv4_cidr = "172.20.0.0/16", ip_family = "ipv4" }]
    }
  }
  mock_resource "aws_kms_key" {
    defaults = {
      arn    = "arn:aws:kms:us-east-1:111111111111:key/12345678-1234-1234-1234-123456789abc"
      id     = "12345678-1234-1234-1234-123456789abc"
      key_id = "12345678-1234-1234-1234-123456789abc"
    }
  }
  mock_resource "aws_sqs_queue" {
    defaults = {
      arn = "arn:aws:sqs:us-east-1:111111111111:recovery-test-karpenter"
      id  = "https://sqs.us-east-1.amazonaws.com/111111111111/recovery-test-karpenter"
    }
  }
  mock_resource "aws_launch_template" {
    defaults = {
      id             = "lt-0123456789abcdef1"
      latest_version = 1
    }
  }
}

override_resource {
  target          = aws_iam_role.karpenter_node
  override_during = plan
  values = {
    arn = "arn:aws:iam::111111111111:role/test-node"
  }
}

override_resource {
  target          = aws_launch_template.karpenter_bootstrap
  override_during = plan
  values = {
    id = "lt-0123456789abcdef0"
  }
}

variables {
  cluster_id                      = "recovery-test"
  vpc_id                          = "vpc-0123456789abcdef0"
  private_subnet_ids              = ["subnet-0123456789abcdef0", "subnet-0123456789abcdef1"]
  cluster_security_group_id       = "sg-0123456789abcdef0"
  vpc_endpoints_security_group_id = "sg-0123456789abcdef1"
  worker_node_ami_id              = "ami-021c3e6039b24a779"
}

run "disabled_preserves_original_bootstrap" {
  command = plan

  assert {
    condition     = length(aws_eks_node_group.bootstrap_recovery) == 0 && length(aws_launch_template.bootstrap_recovery) == 0
    error_message = "Recovery capacity must be opt-in."
  }
  assert {
    condition     = length(aws_eks_node_group.karpenter_bootstrap) == 1 && aws_launch_template.karpenter_bootstrap.image_id == var.worker_node_ami_id && aws_eks_node_group.karpenter_bootstrap[0].ami_type == "CUSTOM" && length(aws_eks_node_group.karpenter_bootstrap[0].taint) == 0
    error_message = "Default plans must retain the original RHEL AMI and leave it untainted."
  }
}

run "recovery_does_not_inherit_custom_image_or_userdata" {
  command = plan

  variables {
    enable_bootstrap_recovery_node_group = true
  }

  assert {
    condition     = aws_eks_node_group.bootstrap_recovery[0].ami_type == "AL2023_x86_64_STANDARD" && aws_eks_node_group.bootstrap_recovery[0].version == "1.34"
    error_message = "Recovery must use EKS-managed AL2023 at the explicit recovery version."
  }
  assert {
    condition     = aws_launch_template.bootstrap_recovery[0].image_id == null && aws_launch_template.bootstrap_recovery[0].user_data == null
    error_message = "The RHEL image and CRI-O user data must not leak into the AL2023 launch template."
  }
  assert {
    condition     = one(aws_eks_node_group.bootstrap_recovery[0].launch_template).id == aws_launch_template.bootstrap_recovery[0].id && one(aws_eks_node_group.bootstrap_recovery[0].launch_template).id != aws_launch_template.karpenter_bootstrap.id
    error_message = "Recovery must reference its own launch template, not the original RHEL template."
  }
  assert {
    condition     = one(aws_launch_template.bootstrap_recovery[0].block_device_mappings).device_name == "/dev/xvda" && one(one(aws_launch_template.bootstrap_recovery[0].block_device_mappings).ebs).encrypted
    error_message = "Recovery needs the AL2023 root device and encrypted storage."
  }
  assert {
    condition     = aws_eks_node_group.bootstrap_recovery[0].node_role_arn == aws_iam_role.karpenter_node.arn && aws_eks_node_group.bootstrap_recovery[0].node_role_arn == aws_eks_node_group.karpenter_bootstrap[0].node_role_arn && toset(aws_eks_node_group.bootstrap_recovery[0].subnet_ids) == toset(var.private_subnet_ids)
    error_message = "Recovery must preserve node-role access and use the existing private subnets."
  }
  assert {
    condition     = aws_launch_template.karpenter_bootstrap.image_id == var.worker_node_ami_id && aws_eks_node_group.karpenter_bootstrap[0].node_group_name == "recovery-test-karpenter-bootstrap" && length(aws_eks_node_group.karpenter_bootstrap[0].taint) == 0
    error_message = "Adding recovery capacity must preserve the original group and its AMI without evictions."
  }
}

run "control_plane_upgrade_does_not_advance_recovery_nodes" {
  command = plan

  variables {
    enable_bootstrap_node_group          = false
    enable_bootstrap_recovery_node_group = true
    cluster_version                     = "1.35"
    bootstrap_recovery_node_version     = "1.34"
  }

  assert {
    condition     = aws_eks_cluster.main.version == "1.35" && aws_eks_node_group.bootstrap_recovery[0].version == "1.34"
    error_message = "Control-plane and recovery node upgrades must remain separate operations."
  }
  assert {
    condition     = length(aws_eks_node_group.karpenter_bootstrap) == 0 && aws_launch_template.karpenter_bootstrap.image_id == var.worker_node_ami_id
    error_message = "The first control-plane upgrade must not recreate the retired group or change the retained RHEL image."
  }
}

run "taints_require_recovery_capacity" {
  command = plan

  variables {
    bootstrap_node_group_taints = [{ key = "seaplane.io/bootstrap-recovery", value = "retiring", effect = "NO_EXECUTE" }]
  }

  expect_failures = [aws_eks_node_group.karpenter_bootstrap[0]]
}

run "taints_apply_only_to_original_group" {
  command = plan

  variables {
    enable_bootstrap_recovery_node_group = true
    bootstrap_node_group_taints          = [{ key = "seaplane.io/bootstrap-recovery", value = "retiring", effect = "NO_EXECUTE" }]
  }

  assert {
    condition     = one(aws_eks_node_group.karpenter_bootstrap[0].taint).effect == "NO_EXECUTE" && length(aws_eks_node_group.bootstrap_recovery[0].taint) == 0
    error_message = "Evacuation taints must not be applied to the replacement capacity."
  }
}

run "reject_kubernetes_style_taint_effect" {
  command = plan

  variables {
    enable_bootstrap_recovery_node_group = true
    bootstrap_node_group_taints          = [{ key = "seaplane.io/bootstrap-recovery", effect = "NoExecute" }]
  }

  expect_failures = [var.bootstrap_node_group_taints]
}

run "retire_original_preserves_recovery_and_shared_resources" {
  command = plan

  variables {
    enable_bootstrap_node_group          = false
    enable_bootstrap_recovery_node_group = true
    bootstrap_node_group_taints          = [{ key = "seaplane.io/bootstrap-recovery", value = "retiring", effect = "NO_EXECUTE" }]
  }

  assert {
    condition     = length(aws_eks_node_group.karpenter_bootstrap) == 0 && length(aws_eks_node_group.bootstrap_recovery) == 1 && aws_eks_node_group.bootstrap_recovery[0].version == "1.34"
    error_message = "Retirement must remove the original group, not merely scale it down, while retaining recovery capacity."
  }
  assert {
    condition     = aws_launch_template.karpenter_bootstrap.image_id == var.worker_node_ami_id && aws_eks_node_group.bootstrap_recovery[0].node_role_arn == aws_iam_role.karpenter_node.arn && aws_iam_instance_profile.karpenter_node.role == aws_iam_role.karpenter_node.name
    error_message = "The original launch template and shared node IAM resources must survive retirement."
  }
  assert {
    condition     = aws_eks_cluster.main.version == "1.34" && length(aws_eks_node_group.bootstrap_recovery[0].taint) == 0
    error_message = "Retiring the original group must not upgrade the control plane or taint replacement capacity."
  }
}

run "reject_removing_last_bootstrap_group" {
  command = plan

  variables {
    enable_bootstrap_node_group          = false
    enable_bootstrap_recovery_node_group = false
  }

  expect_failures = [var.enable_bootstrap_node_group]
}

run "restore_original_alongside_recovery" {
  command = plan

  variables {
    cluster_version                     = "1.36"
    enable_bootstrap_node_group          = true
    enable_bootstrap_recovery_node_group = true
    bootstrap_recovery_node_version     = "1.36"
    bootstrap_node_group_taints          = []
  }

  assert {
    condition     = length(aws_eks_node_group.karpenter_bootstrap) == 1 && length(aws_eks_node_group.bootstrap_recovery) == 1 && aws_eks_node_group.karpenter_bootstrap[0].node_group_name == "recovery-test-karpenter-bootstrap" && length(aws_eks_node_group.karpenter_bootstrap[0].taint) == 0
    error_message = "Restore the original group without eviction taints before retiring recovery capacity."
  }
}
