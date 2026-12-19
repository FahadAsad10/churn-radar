#!/bin/bash
# Create or update everything. Run it in Azure Cloud Shell (Bash), which already has the
# Azure CLI and your login:
#
#   git clone https://github.com/FahadAsad10/churn-radar && cd churn-radar
#   bash deploy/azure/deploy.sh you@example.com
#
# Optional: BRANCH=main RG=churn-radar REGIONS="italynorth westeurope" VM_SIZE=Standard_B1s bash deploy/azure/deploy.sh you@example.com
set -euo pipefail
EMAIL=${1:?"usage: bash deploy/azure/deploy.sh you@example.com"}
RG=${RG:-churn-radar}
VM_SIZE=${VM_SIZE:-Standard_B2ats_v2}
# Student subscriptions only allow some regions; the first one that accepts the deployment wins.
REGIONS=${REGIONS:-"italynorth germanywestcentral swedencentral northeurope westeurope francecentral uksouth eastus2 centralindia"}
HERE=$(cd "$(dirname "$0")" && pwd)
BRANCH=${BRANCH:-main}
PARAMS=(alertEmail="$EMAIL" vmSize="$VM_SIZE" branch="$BRANCH")

for p in Microsoft.Compute Microsoft.Network Microsoft.OperationalInsights Microsoft.Insights Microsoft.ManagedIdentity Microsoft.AlertsManagement; do
  az provider register --namespace "$p" >/dev/null
done

LOCATION=$(az group show -n "$RG" --query location -o tsv 2>/dev/null || true)
if [ -z "$LOCATION" ]; then
  for region in $REGIONS; do
    restricted=$(az vm list-skus -l "$region" --size "$VM_SIZE" --resource-type virtualMachines \
      --query "[?name=='$VM_SIZE'] | [0].restrictions | length(@)" -o tsv 2>/dev/null || echo x)
    if [ "$restricted" != "0" ]; then echo "  $region: $VM_SIZE not available, skipping"; continue; fi
    az group create -n "$RG" -l "$region" -o none
    if az deployment group validate -g "$RG" -f "$HERE/main.bicep" -p "${PARAMS[@]}" -o none 2>/tmp/validate.err; then
      LOCATION=$region; break
    fi
    echo "  $region: not allowed for this subscription ($(grep -o 'RequestDisallowedByAzure\|RequestDisallowedByPolicy\|[A-Za-z]*Error' /tmp/validate.err | head -1)), trying the next region"
    az group delete -n "$RG" --yes --no-wait
    az group wait -n "$RG" --deleted 2>/dev/null || true
  done
fi
[ -n "$LOCATION" ] || { echo "No region accepted the deployment. Set REGIONS to one your subscription allows."; exit 1; }

echo "Deploying to $LOCATION (about 5 minutes, then the server builds the app for another 5 to 10)..."
az deployment group create -g "$RG" -n churn-radar -f "$HERE/main.bicep" -p "${PARAMS[@]}" -o none
out() { az deployment group show -g "$RG" -n churn-radar --query "properties.outputs.$1.value" -o tsv; }
URL=$(out appUrl)

echo "Waiting for $URL to answer (the first boot builds the image and gets an HTTPS certificate)..."
for _ in $(seq 90); do
  if curl -sf "$URL/_stcore/health" >/dev/null 2>&1; then break; fi
  sleep 10
done

echo
echo "App:        $URL"
echo "Monitoring: $(out workbookUrl)"
echo
echo "For deploys from GitHub Actions, add these repository variables:"
echo "  AZURE_CLIENT_ID=$(out githubClientId)"
echo "  AZURE_TENANT_ID=$(out tenantId)"
echo "  AZURE_SUBSCRIPTION_ID=$(out subscriptionId)"
echo "  AZURE_RESOURCE_GROUP=$RG"
echo "  AZURE_APP_URL=$URL"
