#!/bin/bash
# Delete everything (the resource group holds every resource this project created).
set -euo pipefail
RG=${RG:-churn-radar}
az group delete -n "$RG" --yes
echo "Deleted resource group $RG."
