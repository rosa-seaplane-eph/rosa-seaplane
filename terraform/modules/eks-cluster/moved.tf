# Preserve the existing node group when introducing the enable switch. With the
# switch disabled, only this instance is destroyed; its role and LT stay intact.
moved {
  from = aws_eks_node_group.karpenter_bootstrap
  to   = aws_eks_node_group.karpenter_bootstrap[0]
}
