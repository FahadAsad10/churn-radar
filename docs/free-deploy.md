# Free production setup: Hugging Face Spaces + GitHub Actions

This is how Churn Radar runs live at **no cost and with no credit card**: the app on a free Hugging Face Space, and the deploy pipeline, monitoring and alerting on GitHub Actions. The [Azure](azure.md) and [AWS](aws.md) templates do the same job on a cloud account.

```mermaid
flowchart LR
    P[Push to main] --> CI[CI: lint, tests,<br/>evaluation quality gates,<br/>Docker build + load test]
    CI -->|passes| D[Deploy workflow]
    D -->|upload, wait for build| S[Hugging Face Space<br/>Docker, free CPU]
    D -->|live evaluation| S
    M[Monitor workflow<br/>every 15 min] -->|health, page, websocket| S
    M --> SP[Status page + badges<br/>status branch]
    M -->|2 failures in a row| I[GitHub issue<br/>email alert]
    M -->|recovered| C[Issue closed<br/>with downtime]
```

## What each part does

| Part | File | What it does |
| --- | --- | --- |
| Quality gates | `churn_radar/evaluate.py` | Fails CI and the Docker build if ROC-AUC, calibration, per-segment AUC, unseen-population AUC or drift miss their limits. A worse model never ships. |
| Deploy | `.github/workflows/deploy-hf.yml`, `deploy/huggingface/push.py` | After CI passes on `main`, mirrors the app into the Space, waits until it is running the new commit, and fails loudly on a build or runtime error. |
| Post-deploy evaluation | `deploy/live_eval.py` | 100 health requests and 25 page loads against the live URL. Checks success rate, p95 latency, the HTTP to HTTPS redirect, and that the websocket upgrades (without it the page loads blank). |
| Monitoring | `.github/workflows/monitor.yml`, `monitoring/check.py` | Every 15 minutes: 5 health requests, a page load and a websocket handshake from GitHub's servers. Keeps 7 days of history. |
| Status page | `status` branch: [`STATUS.md`](https://github.com/FahadAsad10/churn-radar/blob/status/STATUS.md) | 24-hour and 7-day uptime, latest and p95 response time, a response-time chart, and an incident log. Plus two live README badges. |
| Alerting | `monitor.yml` | Two failed checks in a row open a GitHub issue assigned to the owner, which sends an email. When the app recovers the issue is closed with the downtime. |

## Turn it on

1. Make a free account at [huggingface.co](https://huggingface.co/join). No card is needed.
2. Create a token at [huggingface.co/settings/tokens](https://huggingface.co/settings/tokens) with the **Write** role.
3. In this GitHub repo, open **Settings → Secrets and variables → Actions → New repository secret** and add `HF_TOKEN` with the token. That is the only setting needed: the Space is created as `<your-hf-username>/churn-radar` and the monitor works out its URL from the token. (Optional variables: `HF_SPACE` for another Space name, `APP_URL` to monitor a different URL.)
4. Run **Actions → Deploy to Hugging Face → Run workflow** once. Every later push to `main` deploys by itself, and the monitor starts on its own schedule.

## Limits worth knowing

- A free Space sleeps after 48 hours without visitors. The monitor's checks count as visits, so it stays awake.
- GitHub can delay scheduled workflows by a few minutes when it is busy, and turns them off after 60 days with no commits to the repo. GitHub emails before that happens.
- Free Spaces have 2 vCPU and 16 GB of memory, which is plenty for this app.
