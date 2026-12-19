# Churn Radar

**An end-to-end machine learning project that predicts which subscription customers are about to cancel, explains why, and suggests what would keep them.** Built with scikit-learn and an interactive Streamlit dashboard, packaged with Docker and tested in CI.

**▶ [Try the live demo](https://fahadasad10.github.io/churn-radar/)**: runs entirely in your browser, nothing to install (first load takes about 30 seconds).

**☁️ Runs in production for free**: every push that passes the tests and the model's evaluation quality gates deploys to a Hugging Face Space. GitHub Actions monitors it every 15 minutes, publishes a [status page](https://github.com/FahadAsad10/churn-radar/blob/status/STATUS.md), and opens an issue (an email alert) when it goes down. See [the free setup](docs/free-deploy.md). The same app ships with infrastructure as code for **Azure** ([Bicep](docs/azure.md): VM, automatic HTTPS, Azure Monitor, availability tests, alerts, workbook) and **AWS** ([CloudFormation](docs/aws.md): EC2, CloudFront, Lambda canary, CloudWatch dashboard, 9 alarms, auto-recovery, budget guard).

![Uptime](https://img.shields.io/endpoint?url=https://raw.githubusercontent.com/FahadAsad10/churn-radar/status/uptime.json) ![Response time](https://img.shields.io/endpoint?url=https://raw.githubusercontent.com/FahadAsad10/churn-radar/status/latency.json)

![Churn Radar overview dashboard](docs/overview.png)

## What it does

- **Overview**: churn rate, the number of high-risk customers, and the **monthly revenue at risk**, plus the customers to call first
- **Model**: compares three models with 5-fold cross-validation and shows ROC curve, confusion matrix, precision, recall, F1 and the features that drive churn
- **Predict a customer**: enter a customer's details, get their churn probability, and see a ranked list of **retention levers** (for example, how much moving them to a two-year contract would cut their risk)
- **Score a CSV**: upload a customer list and download it ranked by risk

| Model insights | What-if retention levers |
| --- | --- |
| ![Model tab](docs/model.png) | ![Predict tab](docs/predict.png) |

## The ML pipeline

1. **Data**: `churn_radar/data.py` generates 7,000 realistic subscription customers (contract, tenure, charges, support tickets, logins, payment method and more). Churn depends on these the way it does in real telecom and SaaS data, with noise so it is not trivially separable. Generating the data keeps the repo self-contained, with no download or private dataset.
2. **Preprocessing**: a scikit-learn `ColumnTransformer` scales numeric features and one-hot encodes categorical ones, inside a single `Pipeline`, so the exact same steps run at training and prediction time.
3. **Model selection**: logistic regression, random forest and histogram gradient boosting are compared with stratified 5-fold CV on ROC-AUC. The best one is refit and evaluated on a held-out 20% test set.
4. **Threshold tuning**: instead of a fixed 0.5 cut-off, the decision threshold is chosen to maximise F1, which handles the class imbalance without distorting the probabilities. Calibrated probabilities matter here because they feed the revenue-at-risk number.
5. **Explainability**: permutation importance on the test set shows which features the model actually relies on.

Typical results:

```
$ python -m churn_radar.train
Churn rate: 31.1% over 7000 customers
  Logistic regression  CV ROC-AUC 0.844
  Random forest        CV ROC-AUC 0.834
  Gradient boosting    CV ROC-AUC 0.830
Best: Logistic regression, threshold 0.34
Test: roc_auc 0.834, pr_auc 0.679, precision 0.567, recall 0.761, f1 0.650
Top drivers: contract, tenure_months, payment_method, monthly_charges
```

The simplest model wins here, which is a useful lesson: always benchmark a linear baseline before reaching for ensembles.

## Run it

```bash
# With Docker (the model is trained during the build)
docker build -t churn-radar .
docker run -p 8501:8501 churn-radar

# Or locally
python -m venv .venv && source .venv/bin/activate
pip install -r requirements-dev.txt
python -m churn_radar.train     # optional: the app trains on first launch if no model exists
streamlit run app.py
```

Open http://localhost:8501.

**Free live demo**: this repo deploys as-is on [Streamlit Community Cloud](https://streamlit.io/cloud). Choose the repo, set the main file to `app.py`, and click Deploy.

## Deploy and monitor

**Free (no card): Hugging Face Spaces + GitHub Actions.** Add a Hugging Face token as the `HF_TOKEN` secret and two repository variables, and every push to `main` that passes CI deploys itself. Then a live load test checks the public URL. The monitor workflow probes the app every 15 minutes (health latency, page load, websocket), keeps a 7-day [status page](https://github.com/FahadAsad10/churn-radar/blob/status/STATUS.md) with uptime, a response-time chart and an incident log, and opens a GitHub issue that emails you after two failed checks in a row. Setup: [docs/free-deploy.md](docs/free-deploy.md).

Both setups give you the app on HTTPS, monitoring from inside and outside, email alerts, self-healing, and redeploys from GitHub Actions through OIDC (no cloud keys stored in GitHub).

**Azure** (free with [Azure for Students](https://azure.microsoft.com/free/students/), no credit card): in Azure Cloud Shell run

```bash
git clone https://github.com/FahadAsad10/churn-radar && cd churn-radar
bash deploy/azure/deploy.sh you@example.com
```

A free-tier Ubuntu VM runs the Docker image behind Caddy (Let's Encrypt HTTPS). The Azure Monitor Agent sends app logs and CPU/memory/disk to Log Analytics. An Application Insights availability test checks the site from outside. 8 alerts email you, and a workbook shows uptime, response time, predictions served and resources on one page. About $7 to $9 a month, so the $100 student credit lasts roughly a year. Details: [docs/azure.md](docs/azure.md).

**AWS**: in AWS CloudShell run `bash deploy/aws/deploy.sh you@example.com`. EC2 behind CloudFront, a Lambda canary every minute, a CloudWatch dashboard, 9 alarms with auto-recover and auto-reboot, and an AWS Budget guard. Details: [docs/aws.md](docs/aws.md).

## Evaluation

`python -m churn_radar.evaluate` goes beyond one test score: bootstrap confidence intervals, calibration, per-segment performance, a fresh unseen population, feature drift (PSI), and the dollar value of a retention campaign that follows the model. It **fails the build** if any quality gate is missed, in CI and inside the Docker build, so a worse model can never reach production. Full report: [reports/evaluation.md](reports/evaluation.md).

| Check | Result | Gate |
| --- | --- | --- |
| Test ROC-AUC (95% CI) | 0.834 (0.812 to 0.855) | ≥ 0.80 |
| Expected calibration error | 0.024 | ≤ 0.05 |
| Worst customer segment AUC | 0.742 (month-to-month) | ≥ 0.70 |
| AUC on 7,000 unseen customers | 0.848 | drop ≤ 0.03 |
| Max feature drift (PSI) | 0.004 | ≤ 0.10 |
| Campaign value vs a random list of the same size | 2.1x ($74.6k vs $35.9k) | |

One honest finding: with a cheap $20 offer, the profit-optimal threshold (0.06) is far below the F1 threshold the app uses (0.34). The model still reaches 92% of the value of calling everyone with 42% of the calls, so which threshold to use depends on call-centre capacity. The report shows both.

After a deploy, `deploy/live_eval.py` checks the live site: success rate and p50/p95/p99 latency under concurrent load, the HTTP to HTTPS redirect, and that the dashboard's websocket upgrades through the CDN.

## Tests

```bash
pytest
```

The suite checks the data generator, that the model clears a minimum ROC-AUC, that retention levers lower risk, that saved models load back identically, and that the whole dashboard renders without errors using Streamlit's `AppTest`. GitHub Actions also runs Ruff, builds the Docker image and smoke-tests it.

## Project layout

```
churn_radar/
  data.py      Synthetic customer data with realistic churn drivers
  model.py     Pipeline, model comparison, threshold tuning, importance, scoring
  train.py     CLI: generate data, train, save models/model.joblib and metrics.json
  evaluate.py  Quality gates: CIs, calibration, slices, drift, business value
  telemetry.py JSON log events that become CloudWatch metrics
app.py         Streamlit dashboard
deploy/azure/  Bicep template, deploy/redeploy/destroy scripts, watchdog
deploy/aws/    CloudFormation template, deploy/redeploy/destroy scripts
deploy/huggingface/  Push to a Hugging Face Space and wait for it to run
deploy/live_eval.py  Live-site load test, HTTPS and websocket checks
monitoring/    Uptime check, status page and badges (run by the Monitor workflow)
reports/       Latest evaluation report
tests/         pytest suite, including a headless dashboard test
```

## Tech stack

Python 3.13 · scikit-learn · pandas · NumPy · Streamlit · Plotly · joblib · Docker · GitHub Actions · pytest · Ruff · Hugging Face Spaces · Azure (Bicep, VMs, Azure Monitor, Log Analytics, Application Insights, managed identity OIDC) · Caddy · AWS (CloudFormation, EC2, CloudFront, Lambda, CloudWatch, SNS, SSM, Budgets, IAM OIDC)

## License

MIT
