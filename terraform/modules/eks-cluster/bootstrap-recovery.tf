# Temporary capacity for recovering a cluster whose original managed node group
# cannot pass EKS's control-plane upgrade version check. Keep its image, launch
# template and Kubernetes version independent of the RHEL bootstrap group.
resource "aws_launch_template" "bootstrap_recovery" {
  count = var.enable_bootstrap_recovery_node_group ? 1 : 0

  name_prefix = "${local.cluster_id}-bootstrap-recovery-"
  tags        = local.common_tags

  # No custom image_id or user_data: EKS selects and bootstraps AL2023.
  metadata_options {
    http_tokens                 = "required"
    http_put_response_hop_limit = 2
  }

  block_device_mappings {
    device_name = "/dev/xvda"
    ebs {
      encrypted   = true
      volume_type = "gp3"
      volume_size = var.worker_node_root_volume_size
    }
  }
}

resource "aws_eks_node_group" "bootstrap_recovery" {
  count = var.enable_bootstrap_recovery_node_group ? 1 : 0

  cluster_name    = aws_eks_cluster.main.name
  node_group_name = "${local.cluster_id}-bootstrap-recovery"
  node_role_arn   = aws_iam_role.karpenter_node.arn
  subnet_ids      = var.private_subnet_ids
  ami_type        = "AL2023_x86_64_STANDARD"
  version         = var.bootstrap_recovery_node_version
  instance_types  = ["m7i.xlarge"]

  launch_template {
    id      = aws_launch_template.bootstrap_recovery[0].id
    version = aws_launch_template.bootstrap_recovery[0].latest_version
  }

  scaling_config {
    desired_size = 2
    min_size     = 2
    max_size     = 2
  }

  update_config {
    max_unavailable = 1
  }

  labels = {
    "seaplane.io/bootstrap-role" = "recovery"
  }

  tags = local.common_tags

  # Do not depend on ArgoCD, Karpenter or addons that themselves depend on
  # bootstrap capacity. VPC CNI and the existing node role are sufficient here.
  depends_on = [
    aws_iam_role_policy_attachment.karpenter_node_managed,
    aws_iam_role_policy.scoped_cni,
    aws_eks_addon.vpc_cni,
  ]
}
