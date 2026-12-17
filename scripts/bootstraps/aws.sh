#!/usr/bin/env sh
# scripts/bootstraps/aws.sh <staging|prod>
#
# One-command bootstrap of the per-environment terraform plumbing:
#   - OIDC assume-role  github-actions-<project>-<env> (ref-scoped trust)
#   - state bucket      <project>-<env>-tfstate (versioned, encrypted)
#   - lock table        <project>-<env>-tfstate-lock
#   - deploy policies   scoped to <project>-<env>-site buckets
#
# Deployment values (PROJECT / AWS_REGION / REPOS) are picked from .env at the
# repo root (gitignored — see .env.sample); nothing deployment-specific lives
# in code. AWS credentials come from the 'prod' profile (or AWS_ACCESS_KEY_ID /
# AWS_SECRET_ACCESS_KEY env vars).
#
# Order-free: the script checks whether the account-level GitHub OIDC provider
# already exists and sets manage_provider accordingly — the first run creates
# it, later runs reuse it.

set -eu

ENV="${1:?usage: scripts/bootstraps/aws.sh <staging|prod>}"
case "$ENV" in
  staging | prod) ;;
  *) echo "usage: scripts/bootstraps/aws.sh <staging|prod>"; exit 1 ;;
esac

# shellcheck disable=SC1007  # CDPATH= cd is the intentional empty-CD cd idiom
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)"
if [ -f "$ROOT/.env" ]; then
  set -a
  . "$ROOT/.env"
  set +a
fi

# Deployment values — required from .env, never hardcoded here.
PROJECT="${PROJECT:?set PROJECT in .env (see .env.sample)}"
AWS_REGION="${AWS_REGION:?set AWS_REGION in .env (see .env.sample)}"
REPOS="${REPOS:?set REPOS in .env (e.g. mathewmusango/my-portfolio)}"

# Space-separated repo list -> JSON array for -var repos (sh would strip inner
# quotes from a JSON literal stored in .env, so the script builds the array).
REPO_JSON=""
for _repo in $REPOS; do
  if [ -n "$REPO_JSON" ]; then
    REPO_JSON="$REPO_JSON, "
  fi
  REPO_JSON="$REPO_JSON\"$_repo\""
done
REPO_JSON="[$REPO_JSON]"

# Credentials — 'prod' profile by default, overridable via env/.env.
AWS_PROFILE="${AWS_PROFILE:-prod}"
export AWS_PROFILE

cd "$ROOT/terraform/bootstrap"

case "$ENV" in
  staging)
    REF_PATTERNS='["ref:refs/heads/main", "environment:staging"]'
    # Deploy jobs declare an environment, so GitHub's OIDC sub is
    # repo:OWNER@*/REPO@*:environment:<name> (not ref-form). Allow the
    # environment form for the env-bearing jobs + keep the ref form as a
    # fallback. Same trust serves deploy/invalidate/toggle roles.
    DEPLOY_REF_PATTERNS='["ref:refs/heads/main", "environment:staging"]'
    ;;
  prod)
    REF_PATTERNS='["ref:refs/tags/v*", "environment:prod"]'
    # The prod deploy jobs declare an environment, so their OIDC sub is
    # repo:OWNER@*/REPO@*:environment:<name> (not the ref form). Allow every
    # environment form the prod jobs present + keep the ref form as a
    # fallback. Same trust serves deploy/invalidate/toggle roles.
    #   environment:pre-prod — the three-environment model, still what `main`
    #     runs; prune it only after the consolidation (#57) has merged.
    #   environment:prod     — the consolidated jobs, where BOTH prod planes
    #     (AWS S3 + Pages) are gated by the same `prod` environment.
    DEPLOY_REF_PATTERNS='["ref:refs/heads/main", "environment:pre-prod", "environment:prod"]'
    ;;
esac

# State backend: the per-env S3 bucket THIS module creates. Each environment's
# first run (greenfield — the bucket doesn't exist yet) applies with local
# state, then migrates to S3; later runs read/write state directly in S3 at
# s3://<project>-<env>-tfstate/ci/terraform.tfstate (same bucket as the main
# module's state, different key; same lock table).
STATE_BUCKET="$PROJECT-$ENV-tfstate"
STATE_KEY="ci/terraform.tfstate"
STATE_LOCK="$PROJECT-$ENV-tfstate-lock"

if aws s3api head-bucket --bucket "$STATE_BUCKET" >/dev/null 2>&1; then
  # Bucket exists -> S3 backend.
  terraform init -input=false -no-color -reconfigure \
    -backend-config="bucket=$STATE_BUCKET" \
    -backend-config="key=$STATE_KEY" \
    -backend-config="region=$AWS_REGION" \
    -backend-config="use_lockfile=true" \
    -backend-config="encrypt=true" >/dev/null
  GREENFIELD=false
else
  # Greenfield: the state bucket is created by this very apply.
  terraform init -input=false -no-color -backend=false -reconfigure >/dev/null
  GREENFIELD=true
fi

# Provider ownership is decided by THIS env's state, not by the live provider:
# - if this env's state owns the resource -> keep managing it (never destroy it)
# - else reuse the account-level provider (created by whichever env owns it)
# - no state yet (first run) -> create it if no provider exists anywhere.
if terraform state list 2>/dev/null | grep -qE '^aws_iam_openid_connect_provider\.github'; then
  MANAGE_PROVIDER=true
  PROVIDER_NOTE="managing (owned by this env's state)"
elif aws iam list-open-id-connect-providers --output text --query 'OpenIDConnectProviderList[].Arn' 2>/dev/null | grep -q "token.actions.githubusercontent.com"; then
  MANAGE_PROVIDER=false
  PROVIDER_NOTE="reusing (provider exists)"
else
  MANAGE_PROVIDER=true
  PROVIDER_NOTE="creating (provider not found)"
fi

# Same ownership rule for the account-level IAM Access Analyzer (one per
# region per account — the env whose state owns it manages it, the other
# env reuses the account analyzer).
if terraform state list 2>/dev/null | grep -qE '^aws_accessanalyzer_analyzer\.account'; then
  MANAGE_ANALYZER=true
  ANALYZER_NOTE="managing (owned by this env's state)"
elif aws accessanalyzer list-analyzers --output text --query 'Analyzers[].Name' 2>/dev/null | grep -q .; then
  MANAGE_ANALYZER=false
  ANALYZER_NOTE="reusing (analyzer exists)"
else
  MANAGE_ANALYZER=true
  ANALYZER_NOTE="creating (analyzer not found)"
fi

terraform apply -auto-approve -no-color -input=false \
  -var "environment=$ENV" \
  -var "aws_region=$AWS_REGION" \
  -var "name_prefix=$PROJECT" \
  -var "role_name=github-actions-$PROJECT-$ENV-terraform" \
  -var "plan_role_name=github-actions-$PROJECT-$ENV-plan" \
  -var "deploy_role_name=github-actions-$PROJECT-$ENV-deploy" \
  -var "invalidate_role_name=github-actions-$PROJECT-$ENV-invalidate" \
  -var "toggle_role_name=github-actions-$PROJECT-$ENV-toggle" \
  -var "repos=$REPO_JSON" \
  -var "state_bucket=$STATE_BUCKET" \
  -var "state_lock_table=$STATE_LOCK" \
  -var "site_bucket_prefix=$PROJECT-$ENV-site" \
  -var "ref_patterns=$REF_PATTERNS" \
  -var "deploy_ref_patterns=$DEPLOY_REF_PATTERNS" \
  -var "manage_provider=$MANAGE_PROVIDER" \
  -var "manage_analyzer=$MANAGE_ANALYZER" \
  -var "tags={\"project\":\"$PROJECT\",\"managed_by\":\"terraform\",\"environment\":\"$ENV\"}"

if [ "$GREENFIELD" = "true" ]; then
  # The bucket now exists -> move this env's state into S3.
  terraform init -input=false -no-color -migrate-state \
    -backend-config="bucket=$STATE_BUCKET" \
    -backend-config="key=$STATE_KEY" \
    -backend-config="region=$AWS_REGION" \
    -backend-config="use_lockfile=true" \
    -backend-config="encrypt=true" >/dev/null
  rm -f terraform.tfstate
fi

echo "Bootstrap complete for $PROJECT/$ENV ($AWS_REGION):"
echo "  terraform role: github-actions-$PROJECT-$ENV-terraform"
echo "  plan role:      github-actions-$PROJECT-$ENV-plan (pull_request, read-only)"
echo "  deploy role:    github-actions-$PROJECT-$ENV-deploy (S3 sync)"
echo "  invalidate role: github-actions-$PROJECT-$ENV-invalidate (edge purge)"
echo "  toggle role:    github-actions-$PROJECT-$ENV-toggle (edge Enabled flip)"
echo "  state bucket:   $STATE_BUCKET (key $STATE_KEY)"
echo "  lock table:     $PROJECT-$ENV-tfstate-lock"
echo "  site buckets:   $PROJECT-$ENV-site*"
echo "  oidc provider:  $PROVIDER_NOTE"
echo "  access analyzer: $ANALYZER_NOTE"
echo "  trust refs:     $REF_PATTERNS"
