# terraform

| Root | State key | Owns |
| --- | --- | --- |
| `bootstrap/` | `ci/terraform.tfstate` | state backends, the OIDC provider and the per-job roles — run once, by a person |
| `infra/site/` | `site/terraform.tfstate` | the private bucket, the distribution and its headers policy |
| `infra/metrics/` | `metrics/terraform.tfstate` | API Gateway, the writer/reader Lambdas, DynamoDB, its own edge |

`modules/` holds the generic per-service leaves the roots compose.

A pull request plans both environments read-only through `Terraform: Plan`, whose jobs assume the
`-plan` roles. A push to `main` applies staging; a `v*` tag applies prod behind the `prod`
reviewer, and only if the tag points at a commit on `main`. No workflow holds a key — each job
assumes its own OIDC role.

Every plan is validated before it applies: both plan jobs run the IAM Access Analyzer
`ValidatePolicy` check against the plan JSON, with the `policy-validation` policy the
bootstrap root attaches to the terraform role. The validator reads `tf.plan.validator.json`,
a copy of the plan whitelist-pruned to the resource keys the bundled `tf-policy-validator`
(0.0.9) accepts — Terraform 1.12 and later write `identity_schema_version` and 1.15 writes
`identity`, and the parser rejects unknown keys. `aws_lambda_permission` resources are excluded
from validation because the parser synthesises an invalid `arn::lambda:::function:` ARN for them.
The paid `CheckNoPublicAccess` check is not run. `terraform apply` uses the unfiltered `tf.plan`.

Free Tier only: private buckets behind CloudFront with OAC, `prevent_destroy` on the stateful
resources, no IP stored by the analytics (CloudFront supplies the geo headers, events expire after
90 days). `local.tfvars` points the metrics root at MiniStack for local work.
