locals {
  approval_directory_central_bucket_region = "us-east-1"
  approval_directory_product_prefix        = "rosa-seaplane"
  approval_directory_enabled = (
    var.zoa_approval_directory_central_account_id != "" &&
    var.zoa_approval_root_approver_uids != ""
  )
  approval_directory_bucket = local.approval_directory_enabled ? format(
    "%s-zoa-approval-directory-%s-%s-an",
    local.approval_directory_product_prefix,
    var.zoa_approval_directory_central_account_id,
    local.approval_directory_central_bucket_region,
  ) : ""
  approval_directory_key = "directory.json"

  approval_directory_env = local.approval_directory_enabled ? {
    ZOA_APPROVAL_DIRECTORY_BUCKET   = local.approval_directory_bucket
    ZOA_APPROVAL_DIRECTORY_KEY      = local.approval_directory_key
    ZOA_APPROVAL_ROOT_APPROVER_UIDS = var.zoa_approval_root_approver_uids
  } : {}

  approval_policy_env = merge(
    var.environment_short != "" ? { ZOA_ENVIRONMENT = var.environment_short } : {},
    {
      ZOA_APPROVAL_ALLOW_SELF_APPROVAL               = tostring(var.zoa_approval_allow_self_approval)
      ZOA_APPROVAL_ENFORCE_REVIEWER_DIRECTORY        = tostring(var.zoa_approval_enforce_reviewer_directory)
      ZOA_APPROVAL_ENFORCE_REVIEWER_ROOT_CHAIN       = tostring(var.zoa_approval_enforce_reviewer_root_chain)
      ZOA_APPROVAL_ENFORCE_REVIEWER_TITLE            = tostring(var.zoa_approval_enforce_reviewer_title)
      ZOA_APPROVAL_ENFORCE_REVIEWER_COUNTRY          = tostring(var.zoa_approval_enforce_reviewer_country)
    },
    var.zoa_approval_e2e_operator_uids != "" ? {
      ZOA_APPROVAL_E2E_OPERATOR_UIDS = var.zoa_approval_e2e_operator_uids
    } : {},
    {
      ZOA_APPROVAL_TITLE_MIN_LEVEL_DEFAULT = var.zoa_approval_title_min_level_default
      ZOA_APPROVAL_TITLE_MIN_LEVEL_STRICT  = var.zoa_approval_title_min_level_strict
    },
  )

  # Merged into API Lambda env only (not Worker).
  approval_lambda_env = merge(local.approval_directory_env, local.approval_policy_env)
}

resource "aws_iam_role_policy" "lambda_approval_directory_s3" {
  count = local.approval_directory_enabled ? 1 : 0

  name = "${local.function_prefix}-approval-directory-s3"
  role = aws_iam_role.lambda.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Action = [
        "s3:GetObject",
        "s3:GetObjectVersion",
      ]
      Resource = "arn:aws:s3:::${local.approval_directory_bucket}/${local.approval_directory_key}"
    }]
  })
}