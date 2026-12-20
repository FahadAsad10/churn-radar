# Free production setup: Streamlit Community Cloud + GitHub Actions

Churn Radar runs live at **https://churn-radar-fahad.streamlit.app** at no cost and with no credit card. The app is hosted on Streamlit Community Cloud, which redeploys on every push to `main`. Monitoring and alerting run on GitHub Actions. The [Azure](azure.md) and [AWS](aws.md) templates do the same job on a cloud account.

```mermaid
flowchart LR
    P[Push to main] --> CI[CI: lint, tests,<br/>evaluation quality gates,<br/>Docker build + load test]
    P --> S[Streamlit Community Cloud<br/>redeploys the app]
    M[Monitor workflow<br/>every 15 min] -->|health, page, websocket| S
    M --> SP[Status page + badges<br/>status branch]
    M -->|2 failures in a row| I[GitHub issue<br/>email alert]
    M -->|recovered| C[Issue closed<br/>with downtime]
```

Streamlit Cloud serves the app's own endpoints under `/~/+/`, so the monitor checks `https://churn-radar-fahad.streamlit.app/~/+/_stcore/health` and the websocket at `/~/+/_stcore/stream`. The URL lives in [`monitoring/target.txt`](../monitoring/target.txt).

## What each part does

| Part | File | What it does |
| --- | --- | --- |
| Quality gates | `churn_radar/evaluate.py` | Fails CI and the Docker build if ROC-AUC, calibration, per-segment AUC, unseen-population AUC or drift miss their limits. A worse model never ships. |
| Deploy | Streamlit Community Cloud | Watches `main` and redeploys on every push. (`deploy-hf.yml` can deploy the Docker image to a Hugging Face Space, but as of December 2026 that needs a paid plan, so it only runs by hand.) |
| Post-deploy evaluation | `deploy/live_eval.py` | 100 health requests and 25 page loads against the live URL. Checks success rate, p95 latency, the HTTP to HTTPS redirect, and that the websocket upgrades (without it the page loads blank). |
| Monitoring | `.github/workflows/monitor.yml`, `monitoring/check.py` | Every 15 minutes: 5 health requests, a page load and a websocket handshake from GitHub's servers. Keeps 7 days of history. |
| Status page | `status` branch: [`STATUS.md`](https://github.com/FahadAsad10/churn-radar/blob/status/STATUS.md) | 24-hour and 7-day uptime, latest and p95 response time, a response-time chart, and an incident log. Plus two live README badges. |
| Alerting | `monitor.yml` | Two failed checks in a row open a GitHub issue assigned to the owner, which sends an email. When the app recovers the issue is closed with the downtime. |

## Turn it on

1. At [share.streamlit.io](https://share.streamlit.io), sign in with GitHub, click **Create app**, pick this repo, branch `main` and file `app.py`, choose Python 3.13 under Advanced settings, and deploy.
2. Put the app URL followed by `/~/+` in `monitoring/target.txt`. The monitor runs every 15 minutes from then on.

## Limits worth knowing

- Community Cloud puts an app to sleep after a stretch with no visitors. The monitor's checks hit the app's own endpoints, and the status page shows it if a check ever lands on a sleeping app.
- GitHub can delay scheduled workflows by a few minutes when it is busy, and turns them off after 60 days with no commits to the repo. GitHub emails before that happens.
