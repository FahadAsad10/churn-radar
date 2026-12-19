#!/bin/bash
# Delete everything the stack created (server, IP, CloudFront, alarms, dashboard, budget).
# CloudFront takes a few minutes to disable before it can be removed.
set -euo pipefail
STACK=${STACK:-churn-radar}
aws cloudformation delete-stack --stack-name "$STACK"
echo "Deleting '$STACK'..."
aws cloudformation wait stack-delete-complete --stack-name "$STACK"
echo "Done. Nothing from this stack is left running."
