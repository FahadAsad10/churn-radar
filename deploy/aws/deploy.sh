#!/bin/bash
# Create or update the whole stack. Run it in AWS CloudShell (it already has the AWS CLI
# and your credentials):
#
#   git clone https://github.com/FahadAsad10/churn-radar && cd churn-radar
#   bash deploy/aws/deploy.sh you@example.com
#
# Optional: STACK=churn-radar INSTANCE_TYPE=t3.small BUDGET=15 bash deploy/aws/deploy.sh you@example.com
# If the account already has a GitHub OIDC provider, add GITHUB_OIDC=false.
set -euo pipefail
EMAIL=${1:?"usage: bash deploy/aws/deploy.sh you@example.com"}
STACK=${STACK:-churn-radar}
HERE=$(cd "$(dirname "$0")" && pwd)

if [ -z "${GITHUB_OIDC:-}" ]; then
  GITHUB_OIDC=true
  if aws iam list-open-id-connect-providers --output text | grep -q token.actions.githubusercontent.com; then
    GITHUB_OIDC=false
  fi
fi

echo "Deploying stack '$STACK' to $(aws configure get region || echo "$AWS_REGION"). The first run takes about 15 minutes."
aws cloudformation deploy \
  --stack-name "$STACK" \
  --template-file "$HERE/template.yaml" \
  --capabilities CAPABILITY_IAM \
  --no-fail-on-empty-changeset \
  --parameter-overrides \
    AlertEmail="$EMAIL" \
    InstanceType="${INSTANCE_TYPE:-t3.micro}" \
    MonthlyBudgetUSD="${BUDGET:-15}" \
    CreateGitHubOidcProvider="$GITHUB_OIDC"

aws cloudformation describe-stacks --stack-name "$STACK" --query 'Stacks[0].Outputs' --output table
echo
echo "Check your inbox and click 'Confirm subscription' in the AWS Notifications email, or alarms won't reach you."
