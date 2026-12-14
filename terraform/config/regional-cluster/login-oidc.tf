module "regional_login_oidc" {
  source = "../../modules/regional-login-oidc"

  regional_id      = var.regional_id
  signer_role_arns = var.authz_tables == null ? [] : [aws_iam_role.platform_api_authz[0].arn]
}

resource "aws_iam_role_policy" "platform_api_login_signing" {
  count = var.authz_tables == null ? 0 : 1
  name  = "cluster-login-signing"
  role  = aws_iam_role.platform_api_authz[0].id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "kms:Sign"
      Resource = module.regional_login_oidc.signing_key_arn
      Condition = {
        StringEquals = { "kms:SigningAlgorithm" = "ECDSA_SHA_256" }
      }
    }]
  })
}

output "login_oidc_issuer_url" {
  description = "Regional issuer URL for AWS IAM hosted-cluster login."
  value       = module.regional_login_oidc.issuer_url
}

output "login_oidc_signing_key_arn" {
  description = "Regional KMS key ARN for AWS IAM hosted-cluster login signing."
  value       = module.regional_login_oidc.signing_key_arn
}

output "login_oidc_signing_key_id" {
  description = "Regional AWS IAM login signing key ID published as the JWT kid."
  value       = module.regional_login_oidc.signing_key_id
}
