#!/bin/bash
# Ship the latest commit to the VM through Azure's Run Command (no SSH).
set -euo pipefail
RG=${RG:-${AZURE_RESOURCE_GROUP:-churn-radar}}
VM=${VM:-churn-radar}
RESULT=$(az vm run-command invoke -g "$RG" -n "$VM" --command-id RunShellScript \
  --scripts "bash /opt/churn-radar/deploy/azure/run.sh" --query "value[0].message" -o tsv)
echo "$RESULT" | tail -25
echo "$RESULT" | grep -q "healthy after" || { echo "Redeploy failed"; exit 1; }
