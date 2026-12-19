# Running Churn Radar on AWS

One CloudFormation template (`deploy/aws/template.yaml`) builds the whole production setup: a server, HTTPS, monitoring, alerts, self-healing and a cost guard. One command creates it, one command deletes it.

## Architecture

```mermaid
flowchart LR
    U[Users] -->|HTTPS| CF[CloudFront<br/>free TLS, websockets]
    CF -->|HTTP :80| EC2[EC2 t3.micro<br/>Docker: Streamlit app]
    EC2 -->|container logs, awslogs driver| L[CloudWatch Logs]
    EC2 -->|memory, disk: CloudWatch agent| M[CloudWatch Metrics]
    L -->|metric filters| M
    C[Lambda canary<br/>every minute] -->|probe /_stcore/health| CF
    C -->|probe| EC2
    C -->|HealthCheck, LatencyMs| M
    M --> A[9 alarms] --> SNS[SNS email]
    A -->|hardware fault: recover<br/>OS hung: reboot| EC2
    M --> D[CloudWatch dashboard]
    GH[GitHub Actions] -->|OIDC role, SSM command| EC2
    B[AWS Budgets] --> SNS2[Email at 80% / forecast 100%]
```

| Piece | What it does | Why this choice |
| --- | --- | --- |
| EC2 `t3.micro` + Elastic IP | Runs the same Docker image as CI. Standard CPU credits (no surprise "unlimited" charges), encrypted gp3 disk, IMDSv2 only, 2 GB swap. | Free-tier eligible. Streamlit needs a long-lived websocket, which rules out Lambda. |
| CloudFront | HTTPS on a `*.cloudfront.net` address with no domain or certificate to buy. Caching off, all headers passed through so the websocket works. | Always-free tier covers 1 TB a month. |
| No SSH | Port 22 is closed. Shell access and deploys go through SSM Session Manager / Run Command. | Smaller attack surface, nothing to leak. |
| Uptime canary (Lambda) | Every minute it calls `/_stcore/health` through CloudFront and on the origin, and publishes `HealthCheck` and `LatencyMs`. | Probing both tells you whether a problem is the CDN or the server. |
| CloudWatch agent | Memory and disk usage, plus the boot and deploy logs. | EC2 does not report memory or disk by itself. |
| App logs → metrics | The app writes one JSON line per prediction (`churn_radar/telemetry.py`). Metric filters turn them into `Predictions`, `HighRiskPredictions` and `AppErrors`. | Business metrics next to system metrics, with no extra service. |
| Alarms | Site down (3 failed checks in a row), slow (> 2 s), app errors, CPU, CPU credits, memory, disk, plus two that act: **auto-recover** on an AWS hardware fault and **auto-reboot** if the OS hangs. | 9 alarms, inside the 10 free ones. |
| Dashboard | Alarm status, uptime, p50/p95 latency, predictions, CPU and credits, memory and disk, CloudFront traffic and 5xx rate, and a table of the latest predictions from Logs Insights. | One screen to answer "is it up, is it fast, is it used". |
| AWS Budgets | Emails at 80% of the monthly budget and when the forecast passes it. | Credits are finite; you hear about it before they run out. |
| GitHub OIDC role | Lets the `Deploy to AWS` workflow redeploy without any AWS keys stored in GitHub, limited to this one instance. | Optional, off until you set two repo variables. |

## Evaluation, before and after deploy

1. **Before**: `python -m churn_radar.evaluate` runs in CI and inside the Docker build. It fails the build if ROC-AUC drops under 0.80, calibration error goes over 0.05, any customer slice falls under 0.70 AUC, the score drops on a fresh population, or features drift (PSI). So a worse model cannot reach the server. Latest report: [`reports/evaluation.md`](../reports/evaluation.md).
2. **After**: `deploy/aws/live_eval.py` load-tests the public URL (200 health requests and 50 page loads, 10 at a time), checks p95 latency and success rate against targets, that HTTP redirects to HTTPS, and that the websocket upgrades through CloudFront (without it the page loads blank). The deploy workflow runs it after every release.
3. **In production**: the canary and alarms keep checking every minute.

## Deploy it

You need an AWS account. New accounts get free credits, which cover this setup for months.

1. Sign in to the AWS console, pick a region near you (top right, for example Europe (Frankfurt)), and open **CloudShell** (the `>_` icon in the top bar).
2. Paste:

   ```bash
   git clone https://github.com/FahadAsad10/churn-radar && cd churn-radar
   bash deploy/aws/deploy.sh you@example.com
   ```

   It takes about 15 minutes (CloudFront is the slow part) and prints the public URL and the dashboard link.
3. Click **Confirm subscription** in the email from AWS Notifications so alarms reach you.
4. Check it from outside: `python3 deploy/aws/live_eval.py https://<your-id>.cloudfront.net`

Optional, deploy on every push: in the GitHub repo go to **Settings → Secrets and variables → Actions → Variables** and add `AWS_DEPLOY_ROLE_ARN` (the `GitHubDeployRoleArn` output) and `AWS_REGION`.

Redeploy by hand: `bash deploy/aws/redeploy.sh`. Delete everything: `bash deploy/aws/destroy.sh`.

## What it costs

Approximate on-demand prices, before credits:

| Item | Per month |
| --- | --- |
| EC2 t3.micro, running all month | about $8 |
| Public IPv4 address | about $3.60 |
| 16 GB gp3 disk | about $1.30 |
| CloudFront, Lambda, CloudWatch (9 alarms, 1 dashboard, under 10 custom metrics), SNS, Budgets | $0, inside the always-free limits |
| **Total** | **about $13, paid from the free credits** |

The default budget is $15 a month. `destroy.sh` removes everything when you are done.

## Debugging

- Boot and deploy logs: CloudWatch Logs group `/churn-radar/bootstrap`.
- App logs: `/churn-radar/app`, one stream per deployed commit.
- A shell on the server: EC2 console → the instance → **Connect** → **Session Manager**.
- Canary results: `/aws/lambda/churn-radar-canary`.
