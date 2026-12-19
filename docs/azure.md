# Running Churn Radar on Azure (free with Azure for Students)

[Azure for Students](https://azure.microsoft.com/free/students/) gives full-time students $100 of credit for 12 months **with no credit card**, plus free services such as 750 hours a month of a small Linux VM. This setup is built to fit inside that. With no card on file nothing can ever be charged: when the credit runs out, Azure simply pauses the subscription.

One Bicep template (`deploy/azure/main.bicep`) builds everything. One command creates it, one deletes it.

## Architecture

```mermaid
flowchart LR
    U[Users] -->|HTTPS| C[Caddy<br/>Let's Encrypt, websockets]
    subgraph VM[Ubuntu VM, B2ats_v2, free tier]
      C --> A[Docker: Streamlit app]
      W[watchdog cron] -->|restart if unhealthy| A
    end
    A -->|JSON events via syslog| AMA[Azure Monitor Agent]
    VM -->|CPU, memory, disk| AMA
    AMA --> LA[Log Analytics]
    T[App Insights availability test<br/>from Amsterdam] -->|/_stcore/health over HTTPS| C
    T --> LA
    LA --> WB[Monitoring workbook]
    LA --> AL[8 alerts] --> E[Email]
    GH[GitHub Actions] -->|OIDC identity, Run Command| VM
```

| Piece | What it does |
| --- | --- |
| Linux VM (`Standard_B2ats_v2`, 2 vCPU, 1 GB, 2 GB swap) | Runs the same Docker image as CI. Free for 750 hours a month on Azure for Students. |
| Caddy | Gets and renews a free Let's Encrypt certificate for `<label>.<region>.cloudapp.azure.com`, redirects HTTP to HTTPS, proxies the websocket. |
| No SSH | Only ports 80 and 443 are open. Deploys and shell commands go through Azure Run Command. |
| Azure Monitor Agent + data collection rule | Sends the app's logs (syslog) and CPU, memory and disk counters to Log Analytics, with a daily cap so it stays inside the 5 GB a month free allowance. |
| App telemetry | The app writes one JSON line per prediction (`churn_radar/telemetry.py`), so the workbook can chart predictions served, high-risk share and a live table of the latest predictions. |
| Application Insights availability test | Checks `/_stcore/health` over HTTPS from outside Azure's network, including the certificate's remaining lifetime. |
| Alerts (email) | Site down, slow (> 2 s), app exception, disk > 85%, CPU > 80%, CPU credits low, memory < 100 MB, VM unavailable. |
| Self-healing | Docker restarts the app if it crashes, a watchdog restarts it after 3 failed health checks, and Azure moves the VM to healthy hardware on a host fault. |
| Workbook | One page: uptime, p50/p95 response time from outside, predictions per hour, CPU/memory/disk, latest predictions, errors and deploys. |
| GitHub OIDC identity | Lets the `Deploy to Azure` workflow redeploy without storing any secret, limited to this one VM. |

## Evaluation, before and after deploy

1. **Before**: `python -m churn_radar.evaluate` runs in CI and inside the Docker build on the VM, and fails if the model gets worse (AUC, calibration, segments, unseen population, drift). A bad model cannot reach the server. Report: [`reports/evaluation.md`](../reports/evaluation.md).
2. **After**: `deploy/live_eval.py` load-tests the public URL and checks p95 latency, success rate, the HTTP to HTTPS redirect and the websocket. The deploy workflow runs it after every release.
3. **In production**: the availability test, the watchdog and the alerts keep checking.

## Deploy it

1. **Get the credit.** Go to [azure.microsoft.com/free/students](https://azure.microsoft.com/free/students/), click **Start free**, and sign in with a Microsoft account. Verify with your **university email**. No card is asked for.
2. Open the [Azure portal](https://portal.azure.com) and click the **Cloud Shell** icon (`>_`) in the top bar. Pick **Bash**, and **No storage account** if it asks.
3. Paste:

   ```bash
   git clone https://github.com/FahadAsad10/churn-radar && cd churn-radar
   bash deploy/azure/deploy.sh you@example.com
   ```

   It finds a region your subscription allows, deploys, and waits until the site answers. That takes about 10 to 15 minutes. At the end it prints the app URL, the workbook link, and five values for GitHub.
4. Optional, deploy on every push: in GitHub go to **Settings → Secrets and variables → Actions → Variables** and add the five `AZURE_*` values it printed.

Redeploy by hand: `bash deploy/azure/redeploy.sh`. Delete everything: `bash deploy/azure/destroy.sh`.

## What it costs

| Item | Per month |
| --- | --- |
| VM, 750 hours | $0 (Azure for Students free service) |
| Static public IP | about $3.65 |
| 30 GB Standard SSD | about $2.40 |
| Log Analytics (capped at 0.15 GB a day) | $0, inside the 5 GB free allowance |
| 6 metric alerts, 2 log alerts, availability test every 15 minutes | about $1 to $3 |
| **Total** | **about $7 to $9, so the $100 credit lasts roughly a year** |

## Debugging

- Boot log: VM → **Boot diagnostics** → **Serial log**, or `Syslog | where ProcessName == "churn-radar-deploy"` in Log Analytics.
- App logs: `Syslog | where ProcessName == "churn-radar"`.
- Run a command on the VM: VM → **Run command** → **RunShellScript**, for example `docker ps` or `docker logs churn-radar --tail 50`.
