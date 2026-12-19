#!/bin/bash
# Ship the latest commit to the running server through SSM (no SSH, no open port 22).
# Used by .github/workflows/deploy-aws.yml and can be run by hand from CloudShell.
set -euo pipefail
STACK=${STACK:-churn-radar}
out() { aws cloudformation describe-stacks --stack-name "$STACK" --query "Stacks[0].Outputs[?OutputKey=='$1'].OutputValue" --output text; }
INSTANCE=$(out InstanceId)

CMD=$(aws ssm send-command --instance-ids "$INSTANCE" --document-name AWS-RunShellScript \
  --comment "churn-radar redeploy" --timeout-seconds 1200 \
  --parameters 'commands=["bash /opt/churn-radar/deploy/aws/run.sh"]' \
  --query Command.CommandId --output text)
echo "SSM command $CMD on $INSTANCE"

for _ in $(seq 120); do
  STATUS=$(aws ssm get-command-invocation --command-id "$CMD" --instance-id "$INSTANCE" --query Status --output text 2>/dev/null || echo Pending)
  case "$STATUS" in
    Success) break ;;
    Failed|Cancelled|TimedOut) break ;;
  esac
  sleep 10
done
aws ssm get-command-invocation --command-id "$CMD" --instance-id "$INSTANCE" --query StandardOutputContent --output text | tail -20
[ "$STATUS" = Success ] || { echo "Redeploy $STATUS"; exit 1; }
echo "Live at $(out AppUrl)"
