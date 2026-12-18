# CI bootstrap — GitHub→AWS identity + per-env state backend.
#
# WARNING (bootstrap drift, 2026-08-28): this module is applied ONLY by
# scripts/bootstraps/aws.sh <staging|prod> with admin credentials. Changes to
# the policies/roles below reach AWS only when that script is re-run — so
# after ANY change to this file, re-run the bootstrap for BOTH environments.
# Prod's role policy once lagged one run behind (missing ProjectDynamoDB /
# dynamodb:* on project tables) and the prod apply failed on
# dynamodb:UpdateTimeToLive while staging was fine — same code, drifted IAM.
provider "aws" {
  region = var.aws_region
}

data "aws_caller_identity" "current" {}

locals {
  provider_arn = (
    var.manage_provider
    ? aws_iam_openid_connect_provider.github[0].arn
    : data.aws_iam_openid_connect_provider.github[0].arn
  )

  # Trust policy for the TERRAFORM role (ref-scoped per environment: main only
  # for staging auto-applies, v* tags for prod plan/apply).
  assume_role_policy_terraform = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = local.provider_arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "token.actions.githubusercontent.com:aud" : "sts.amazonaws.com"
        }
        StringLike = {
          "token.actions.githubusercontent.com:sub" : [
            # GitHub's sub claim includes node IDs since 2025:
            #   repo:OWNER@<owner-id>/REPO@<repo-id>:ref:refs/<ref>
            # so each repo pattern wildcards both IDs with @*; ref_patterns
            # then scopes the ref (e.g. main only for staging, v* tags for prod).
            for pair in setproduct(var.repos, var.ref_patterns) :
            "repo:${replace(pair[0], "/", "@*/")}@*:${pair[1]}"
          ]
        }
      }
    }]
  })

  # Trust policy for the DEPLOY role. The deploy workflows fire via
  # workflow_run, which runs on the DEFAULT branch (main) even when triggered
  # by a tag's CI success — so the deploy role must trust refs/heads/main; the
  # tag-only intent is enforced by deploy-prod.yml's own v*-branch gate (2026-08-28:
  # the prod deploy failed AssumeRole because it trusted refs/tags/v* only).
  assume_role_policy_deploy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = local.provider_arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "token.actions.githubusercontent.com:aud" : "sts.amazonaws.com"
        }
        StringLike = {
          "token.actions.githubusercontent.com:sub" : [
            for pair in setproduct(var.repos, var.deploy_ref_patterns) :
            "repo:${replace(pair[0], "/", "@*/")}@*:${pair[1]}"
          ]
        }
      }
    }]
  })

  assume_role_policy_plan = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = local.provider_arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "token.actions.githubusercontent.com:aud" : "sts.amazonaws.com"
        }
        StringLike = {
          "token.actions.githubusercontent.com:sub" : [
            for pair in setproduct(var.repos, ["pull_request", "environment:${var.environment}"]) :
            "repo:${replace(pair[0], "/", "@*/")}@*:${pair[1]}"
          ]
        }
      }
    }]
  })
}

# ---------------------------------------------------------------------------
# OIDC identity provider for GitHub Actions
# (account-global: created once by the first environment, reused by the rest)
# ---------------------------------------------------------------------------
resource "aws_iam_openid_connect_provider" "github" {
  count = var.manage_provider ? 1 : 0

  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
  # GitHub's OIDC signing certificate thumbprints (SHA-1 of the DER certs from
  # https://token.actions.githubusercontent.com/.well-known/jwks). GitHub rotates
  # these keys — keep the original AND the current ones; a stale list makes STS
  # deny the assume with "Not authorized to perform sts:AssumeRoleWithWebIdentity".
  thumbprint_list = [
    "6938fd4d98bab03faadb97b34396831e3780aea1", # original GitHub OIDC key
    "ca435a638a8cfed6b89364e064e08460b91c6250", # current GitHub OIDC key
    "38e9b30b3a023a1b72309921a69a42fcc496c42c", # current GitHub OIDC key
    "4f3e9ad8c9a6f5eb3173006f4fa630e28f43dce9", # current GitHub OIDC key
  ]
}

data "aws_iam_openid_connect_provider" "github" {
  count = var.manage_provider ? 0 : 1
  url   = "https://token.actions.githubusercontent.com"
}

# IAM Access Analyzer — account-level findings (external access + unused
# access, e.g. WAF/VPC actions unused while enable_waf/enable_vpc are off).
# Account-global like the OIDC provider: one analyzer per region per account,
# created by whichever env's state owns it (manage_analyzer), reused by the
# other. Findings appear in the console: IAM -> Access Analyzer.
resource "aws_accessanalyzer_analyzer" "account" {
  count         = var.manage_analyzer ? 1 : 0
  analyzer_name = "${var.name_prefix}-analyzer"
  type          = "ACCOUNT"
  tags          = var.tags
}

# ---------------------------------------------------------------------------
# Role — assumed by GitHub Actions (OIDC), scoped per repo
# ---------------------------------------------------------------------------
resource "aws_iam_role" "terraform" {
  name = var.role_name

  assume_role_policy = local.assume_role_policy_terraform
  tags               = var.tags
}

# Plan role — read-only for pull_request terraform plans.
resource "aws_iam_role" "plan" {
  name = var.plan_role_name

  assume_role_policy = local.assume_role_policy_plan
  tags               = var.tags
}

# Deploy role — content sync (S3) only. Least privilege: the sync token never
# carries edge permissions (and vice versa); the wide terraform role never sees
# content writes.
resource "aws_iam_role" "deploy" {
  name = var.deploy_role_name

  assume_role_policy = local.assume_role_policy_deploy
  tags               = var.tags
}

# Edge invalidation role — CloudFront invalidation only.
resource "aws_iam_role" "invalidate" {
  name = var.invalidate_role_name

  assume_role_policy = local.assume_role_policy_deploy
  tags               = var.tags
}

# Edge toggle role — flip Enabled on the project's distributions only.
resource "aws_iam_role" "toggle" {
  name = var.toggle_role_name

  assume_role_policy = local.assume_role_policy_deploy
  tags               = var.tags
}

moved {
  from = aws_iam_role.toggle[0]
  to   = aws_iam_role.toggle
}

# --- Policy: terraform plan/apply on the metrics stack ---------------------
# Read + write on the my-portfolio-* resources (scoped by name prefix). IAM is
# scoped to project roles/policies (+ PassRole to the lambda roles only);
# ec2:/apigateway:/cloudfront: stay broad because those APIs don't support
# resource-level IAM conditions (AWS limitation).
resource "aws_iam_policy" "metrics_terraform" {
  name        = "${var.name_prefix}-${var.environment}-metrics-terraform"
  description = "Allow GitHub Actions to plan/apply the ${var.name_prefix} metrics terraform stack."
  # checkov:skip=CKV_AWS_290:MetricsStack statement is broad because CloudFront/API GW/EC2 actions are not resource-scopable (AWS limitation)
  # checkov:skip=CKV_AWS_355:MetricsStack needs Resource '*' for CloudFront/API GW/EC2 actions; S3/DynamoDB/state/IAM are scoped in their own statements
  # checkov:skip=CKV_AWS_289:MetricsStack includes permission-granting actions (lambda:AddPermission, ec2:AuthorizeSecurityGroupIngress) — AWS limitation + OIDC CI-role-only
  # checkov:skip=CKV_AWS_286:MetricsStack's broad write surface is required to manage the stack; the role is assumable only by this repo's CI (OIDC)

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "DenyAccountAdmin"
        Effect = "Deny"
        Action = [
          "iam:CreateUser", "iam:DeleteUser", "iam:UpdateUser",
          "iam:*AccessKey", "iam:*LoginProfile",
          "iam:CreateGroup", "iam:DeleteGroup",
          "iam:*GroupPolicy", "iam:*UserPolicy", "iam:*UserToGroup",
          "iam:*PasswordPolicy", "iam:*OpenIDConnectProvider*",
          "iam:*SAMLProvider*", "iam:*InstanceProfile*",
          "iam:*ServiceLinkedRole", "iam:*VirtualMFADevice",
          "iam:UploadServerCertificate", "iam:DeleteServerCertificate",
          "organizations:*", "account:*", "sts:AssumeRole",
        ]
        Resource = "*"
      },
      {
        Sid    = "StateBackend"
        Effect = "Allow"
        Action = [
          "s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:ListBucket"
        ]
        Resource = [
          "arn:aws:s3:::${var.state_bucket}",
          "arn:aws:s3:::${var.state_bucket}/*",
        ]
      },
      {
        Sid    = "StateLock"
        Effect = "Allow"
        Action = [
          "dynamodb:GetItem", "dynamodb:PutItem", "dynamodb:DeleteItem",
          "dynamodb:DescribeTable"
        ]
        Resource = "arn:aws:dynamodb:${var.aws_region}:${data.aws_caller_identity.current.account_id}:table/${var.state_lock_table}"
      },
      {
        Sid    = "MetricsStack"
        Effect = "Allow"
        Action = [
          "dynamodb:CreateTable", "dynamodb:DeleteTable", "dynamodb:DescribeTable",
          "dynamodb:UpdateTable", "dynamodb:ListTables", "dynamodb:TagResource",
          "dynamodb:UntagResource", "dynamodb:ListTagsOfResource",
          "dynamodb:DescribeContinuousBackups", "dynamodb:DescribeTimeToLive",
          "lambda:CreateFunction", "lambda:ListFunctions",
          "apigateway:POST", "apigateway:GET", "apigateway:PATCH", "apigateway:DELETE",
          "apigateway:PUT", "apigateway:CreateApiKey", "apigateway:TagResource", "apigateway:UntagResource",
          "apigateway:GetTags",
          "cloudfront:CreateDistribution", "cloudfront:UpdateDistribution", "cloudfront:DeleteDistribution",
          "cloudfront:GetDistribution", "cloudfront:ListDistributions", "cloudfront:ListTagsForResource",
          "cloudfront:TagResource", "cloudfront:UntagResource",
          "cloudfront:CreateOriginAccessControl", "cloudfront:UpdateOriginAccessControl",
          "cloudfront:DeleteOriginAccessControl", "cloudfront:GetOriginAccessControl",
          "cloudfront:ListOriginAccessControls",
          "cloudfront:GetDistributionConfig",
          "cloudfront:CreateFunction", "cloudfront:UpdateFunction", "cloudfront:DeleteFunction",
          "cloudfront:GetFunction", "cloudfront:DescribeFunction", "cloudfront:ListFunctions",
          "cloudfront:PublishFunction",
          "cloudfront:CreateOriginRequestPolicy", "cloudfront:UpdateOriginRequestPolicy",
          "cloudfront:DeleteOriginRequestPolicy", "cloudfront:GetOriginRequestPolicy",
          "cloudfront:CreateResponseHeadersPolicy", "cloudfront:UpdateResponseHeadersPolicy",
          "cloudfront:DeleteResponseHeadersPolicy", "cloudfront:GetResponseHeadersPolicy",
          "cloudfront:ListResponseHeadersPolicies",
          "wafv2:CreateWebACL", "wafv2:UpdateWebACL", "wafv2:DeleteWebACL", "wafv2:GetWebACL",
          "wafv2:AssociateWebACL", "wafv2:DisassociateWebACL",
          "ec2:CreateVpc", "ec2:DeleteVpc", "ec2:CreateSubnet", "ec2:DeleteSubnet",
          "ec2:CreateSecurityGroup", "ec2:DeleteSecurityGroup", "ec2:AuthorizeSecurityGroupIngress",
          "ec2:AuthorizeSecurityGroupEgress", "ec2:RevokeSecurityGroupIngress", "ec2:RevokeSecurityGroupEgress",
          "ec2:CreateVpcEndpoint", "ec2:DeleteVpcEndpoint", "ec2:DescribeVpcEndpoints",
          "ec2:DescribeVpcs", "ec2:DescribeSubnets", "ec2:DescribeSecurityGroups",
          "ec2:DescribePrefixLists", "ec2:DescribeAvailabilityZones", "ec2:DescribeRouteTables",
          "ec2:CreateTags", "ec2:DeleteTags",
          "logs:CreateLogGroup", "logs:DeleteLogGroup", "logs:DescribeLogGroups",
          "logs:ListTagsLogGroup", "logs:TagResource", "logs:UntagResource",
          "sts:GetCallerIdentity"
        ]
        Resource = "*"
      },
      {
        Sid    = "MetricsLambda"
        Effect = "Allow"
        Action = [
          "lambda:UpdateFunctionCode", "lambda:UpdateFunctionConfiguration",
          "lambda:DeleteFunction", "lambda:GetFunction", "lambda:GetFunctionConfiguration",
          "lambda:ListVersionsByFunction", "lambda:GetPolicy", "lambda:GetFunctionCodeSigningConfig",
          "lambda:GetRuntimeManagementConfig",
          "lambda:AddPermission", "lambda:RemovePermission",
          "lambda:TagResource", "lambda:UntagResource", "lambda:ListTags",
          "lambda:PutFunctionConcurrency", "lambda:DeleteFunctionConcurrency", "lambda:GetFunctionConcurrency",
        ]
        Resource = [
          "arn:aws:lambda:${var.aws_region}:${data.aws_caller_identity.current.account_id}:function:${var.name_prefix}-*",
          "arn:aws:lambda:${var.aws_region}:${data.aws_caller_identity.current.account_id}:function:${var.name_prefix}-*:*",
        ]
      },
      {
        Sid    = "ProjectS3"
        Effect = "Allow"
        # All S3 on the PROJECT buckets only (state + site). s3:* avoids the
        # provider's ever-growing read set (ACL/tagging/versioning/policy ...)
        # while staying scoped to this project's buckets.
        Action = ["s3:*"]
        Resource = [
          "arn:aws:s3:::${var.state_bucket}",
          "arn:aws:s3:::${var.state_bucket}/*",
          "arn:aws:s3:::${var.site_bucket_prefix}*",
          "arn:aws:s3:::${var.site_bucket_prefix}*/*",
        ]
      },
      {
        Sid    = "ProjectDynamoDB"
        Effect = "Allow"
        # All DynamoDB on the PROJECT tables only (metrics + any future).
        # dynamodb:* avoids the provider's growing read set (TTL, contributor
        # insights, replica autoscaling, streams ...) while staying scoped.
        Action = ["dynamodb:*"]
        Resource = [
          "arn:aws:dynamodb:${var.aws_region}:${data.aws_caller_identity.current.account_id}:table/${var.name_prefix}-*",
          "arn:aws:dynamodb:${var.aws_region}:${data.aws_caller_identity.current.account_id}:table/${var.name_prefix}-*/index/*",
        ]
      },
      {
        Sid    = "IAMManage"
        Effect = "Allow"
        # Role + inline-policy management on THIS project's roles only (the
        # metrics lambda roles the stack creates). GetRole is restrictable, so
        # it's scoped too.
        Action = [
          "iam:CreateRole", "iam:DeleteRole", "iam:GetRole",
          "iam:PutRolePolicy", "iam:DeleteRolePolicy", "iam:GetRolePolicy",
          "iam:ListRolePolicies", "iam:ListAttachedRolePolicies", "iam:UpdateAssumeRolePolicy",
          "iam:AttachRolePolicy", "iam:DetachRolePolicy", "iam:TagRole", "iam:UntagRole"
        ]
        Resource = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:role/${var.name_prefix}-*"
      },
      {
        Sid    = "IAMList"
        Effect = "Allow"
        # Read-only list actions — not resource-restrictable (IAM API limitation).
        Action   = ["iam:ListRoles", "iam:ListPolicies"]
        Resource = "*"
      },
      {
        Sid    = "IAMPolicy"
        Effect = "Allow"
        # Policy lifecycle + version management for this project's managed
        # policies (the metrics lambda policies carry tags, so TagPolicy is
        # required on create/update; version actions cover in-place updates
        # and the 5-version delete dance on destroy).
        Action = [
          "iam:CreatePolicy", "iam:DeletePolicy", "iam:GetPolicy",
          "iam:CreatePolicyVersion", "iam:DeletePolicyVersion",
          "iam:GetPolicyVersion", "iam:ListPolicyVersions",
          "iam:TagPolicy", "iam:UntagPolicy",
        ]
        Resource = [
          "arn:aws:iam::${data.aws_caller_identity.current.account_id}:policy/${var.name_prefix}-*",
          "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole",
        ]
      },
      {
        Sid    = "IAMPassRole"
        Effect = "Allow"
        Action = ["iam:PassRole"]
        Resource = [
          "arn:aws:iam::${data.aws_caller_identity.current.account_id}:role/${var.name_prefix}-${var.environment}-metrics-writer-role",
          "arn:aws:iam::${data.aws_caller_identity.current.account_id}:role/${var.name_prefix}-${var.environment}-metrics-reader-role",
        ]
        Condition = {
          StringEquals = { "iam:PassedToService" = "lambda.amazonaws.com" }
        }
      },
    ]
  })
}

# --- Policy: read-only terraform plan (PR visibility) -----------------------
resource "aws_iam_policy" "plan_read" {
  name        = "${var.name_prefix}-${var.environment}-plan-read"
  description = "Allow GitHub Actions to plan the ${var.name_prefix} ${var.environment} terraform stacks without writing."
  # checkov:skip=CKV_AWS_355:Service read actions (ec2/cloudfront/apigateway/logs/wafv2/sts) do not support resource-level scoping
  # checkov:skip=CKV_AWS_290:Resource '*' is required for read-only describe/list actions that are not resource-scopable (AWS limitation)

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "StateRead"
        Effect = "Allow"
        Action = ["s3:GetObject", "s3:ListBucket", "s3:GetBucketLocation"]
        Resource = [
          "arn:aws:s3:::${var.state_bucket}",
          "arn:aws:s3:::${var.state_bucket}/*",
        ]
      },
      {
        Sid    = "ProjectS3Read"
        Effect = "Allow"
        Action = ["s3:Get*", "s3:List*"]
        Resource = [
          "arn:aws:s3:::${var.state_bucket}",
          "arn:aws:s3:::${var.state_bucket}/*",
          "arn:aws:s3:::${var.site_bucket_prefix}*",
          "arn:aws:s3:::${var.site_bucket_prefix}*/*",
        ]
      },
      {
        Sid    = "ProjectDynamoDBRead"
        Effect = "Allow"
        Action = ["dynamodb:Describe*", "dynamodb:Get*", "dynamodb:List*"]
        Resource = [
          "arn:aws:dynamodb:${var.aws_region}:${data.aws_caller_identity.current.account_id}:table/${var.name_prefix}-*",
          "arn:aws:dynamodb:${var.aws_region}:${data.aws_caller_identity.current.account_id}:table/${var.name_prefix}-*/index/*",
        ]
      },
      {
        Sid    = "ProjectLambdaRead"
        Effect = "Allow"
        Action = ["lambda:Get*", "lambda:List*"]
        Resource = [
          "arn:aws:lambda:${var.aws_region}:${data.aws_caller_identity.current.account_id}:function:${var.name_prefix}-*",
          "arn:aws:lambda:${var.aws_region}:${data.aws_caller_identity.current.account_id}:function:${var.name_prefix}-*:*",
        ]
      },
      {
        Sid    = "ProjectIAMRead"
        Effect = "Allow"
        Action = ["iam:Get*", "iam:List*"]
        Resource = [
          "arn:aws:iam::${data.aws_caller_identity.current.account_id}:role/${var.name_prefix}-*",
          "arn:aws:iam::${data.aws_caller_identity.current.account_id}:policy/${var.name_prefix}-*",
          "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole",
          "arn:aws:iam::aws:policy/AWSXRayDaemonWriteAccess",
        ]
      },
      {
        Sid      = "IAMList"
        Effect   = "Allow"
        Action   = ["iam:ListRoles", "iam:ListPolicies"]
        Resource = "*"
      },
      {
        Sid    = "ServiceReadOnly"
        Effect = "Allow"
        Action = [
          "ec2:Describe*",
          "apigateway:GET",
          "cloudfront:Get*", "cloudfront:List*", "cloudfront:Describe*",
          "wafv2:Get*", "wafv2:List*",
          "logs:Describe*", "logs:List*",
          "lambda:ListFunctions", "lambda:GetAccountSettings",
          "sts:GetCallerIdentity",
        ]
        Resource = "*"
      },
    ]
  })
}

# --- Policy: S3 site deploy (gh-pages → S3 sync) — content only ----------
resource "aws_iam_policy" "site_sync" {
  name        = "${var.name_prefix}-${var.environment}-site-sync"
  description = "Allow GitHub Actions to sync the site content to the project S3 site bucket (no bucket-policy or edge permissions)."

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "SiteBucket"
        Effect = "Allow"
        Action = [
          "s3:PutObject", "s3:DeleteObject", "s3:ListBucket",
          "s3:GetBucketLocation",
        ]
        Resource = [
          "arn:aws:s3:::${var.site_bucket_prefix}*",
          "arn:aws:s3:::${var.site_bucket_prefix}*/*",
        ]
      },
    ]
  })
}

# --- Policy: CloudFront invalidation (edge purge) ------------------------
resource "aws_iam_policy" "edge_invalidate" {
  name        = "${var.name_prefix}-${var.environment}-edge-invalidate"
  description = "Allow GitHub Actions to create CloudFront invalidations."
  # checkov:skip=CKV_AWS_355:CloudFront invalidation actions require Resource '*' (AWS API limitation)
  # checkov:skip=CKV_AWS_290:cloudfront:CreateInvalidation on '*' is required — invalidation actions are not resource-scopable (AWS limitation)

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "EdgeInvalidate"
        Effect = "Allow"
        Action = [
          "cloudfront:CreateInvalidation", "cloudfront:GetInvalidation",
          "cloudfront:ListDistributions",
        ]
        Resource = "*"
      },
    ]
  })
}

# --- Policy: CloudFront toggle (Enabled flip) ----------------------------
resource "aws_iam_policy" "edge_toggle" {
  name        = "${var.name_prefix}-${var.environment}-edge-toggle"
  description = "Allow GitHub Actions to flip Enabled on the project's CloudFront distributions (toggle-env)."
  # checkov:skip=CKV_AWS_355:CloudFront distribution actions require Resource '*' (AWS API limitation)
  # checkov:skip=CKV_AWS_290:cloudfront:UpdateDistribution on '*' is required — not resource-scopable (AWS API limitation)

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "EdgeToggle"
        Effect = "Allow"
        Action = [
          "cloudfront:GetDistribution", "cloudfront:ListDistributions",
          "cloudfront:UpdateDistribution",
        ]
        Resource = "*"
      },
    ]
  })
}

moved {
  from = aws_iam_policy.edge_toggle[0]
  to   = aws_iam_policy.edge_toggle
}

resource "aws_iam_role_policy_attachment" "metrics_terraform" {
  role       = aws_iam_role.terraform.name
  policy_arn = aws_iam_policy.metrics_terraform.arn
}

resource "aws_iam_role_policy_attachment" "plan_read" {
  role       = aws_iam_role.plan.name
  policy_arn = aws_iam_policy.plan_read.arn
}

resource "aws_iam_role_policy_attachment" "plan_policy_validation" {
  role       = aws_iam_role.plan.name
  policy_arn = aws_iam_policy.policy_validation.arn
}

resource "aws_iam_role_policy_attachment" "site_sync" {
  role       = aws_iam_role.deploy.name
  policy_arn = aws_iam_policy.site_sync.arn
}

resource "aws_iam_role_policy_attachment" "edge_invalidate" {
  role       = aws_iam_role.invalidate.name
  policy_arn = aws_iam_policy.edge_invalidate.arn
}

resource "aws_iam_role_policy_attachment" "edge_toggle" {
  role       = aws_iam_role.toggle.name
  policy_arn = aws_iam_policy.edge_toggle.arn
}

moved {
  from = aws_iam_role_policy_attachment.edge_toggle[0]
  to   = aws_iam_role_policy_attachment.edge_toggle
}

# ---------------------------------------------------------------------------
# Terraform state backend (S3 bucket + DynamoDB lock) — used by the metrics
# stack's versions.tf and by CI, so every plan/apply shares one state.
# ---------------------------------------------------------------------------
resource "aws_s3_bucket" "tfstate" {
  bucket = var.state_bucket
  tags   = var.tags
  # checkov:skip=CKV_AWS_144:Cross-region replication = extra cost — single-region personal site (free tier)
  # checkov:skip=CKV2_AWS_62:No S3 event consumers — nothing triggers on bucket events
  # checkov:skip=CKV_AWS_18:Access logging skipped — low-traffic personal site (deliberate)
  # checkov:skip=CKV2_AWS_61:No lifecycle — state versions kept indefinitely for recovery
}

resource "aws_s3_bucket_versioning" "tfstate" {
  bucket = aws_s3_bucket.tfstate.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "tfstate" {
  bucket = aws_s3_bucket.tfstate.id
  rule {
    apply_server_side_encryption_by_default {
      # aws:kms with the AWS-managed key (alias/aws/s3) — KMS encryption at zero cost.
      sse_algorithm     = "aws:kms"
      kms_master_key_id = "alias/aws/s3"
    }
  }
}

resource "aws_s3_bucket_public_access_block" "tfstate" {
  bucket                  = aws_s3_bucket.tfstate.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_dynamodb_table" "tfstate_lock" {
  name = var.state_lock_table
  # checkov:skip=CKV_AWS_28:Point-in-time recovery not needed for the state lock table (recreatable)
  billing_mode                = "PAY_PER_REQUEST"
  hash_key                    = "LockID"
  deletion_protection_enabled = true

  attribute {
    name = "LockID"
    type = "S"
  }

  server_side_encryption {
    enabled = true
  }

  tags = var.tags
}

resource "aws_iam_policy" "policy_validation" {
  name        = "${var.name_prefix}-${var.environment}-policy-validation"
  description = "Allow GitHub Actions to validate IAM policies with Access Analyzer."
  # checkov:skip=CKV_AWS_355:access-analyzer policy-validation actions take no resource ARN

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "AccessAnalyzer"
        Effect = "Allow"
        Action = [
          "access-analyzer:ValidatePolicy",
          "access-analyzer:CheckNoPublicAccess",
          "access-analyzer:CheckNoNewAccess",
          "access-analyzer:CheckAccessNotGranted"
        ]
        Resource = "*"
      }
    ]
  })

  tags = var.tags
}

resource "aws_iam_role_policy_attachment" "policy_validation" {
  role       = aws_iam_role.terraform.name
  policy_arn = aws_iam_policy.policy_validation.arn
}
