"""Offline evaluation with quality gates, run in CI before anything ships.

It goes further than the headline test score that `train` prints:

1. Test metrics with bootstrap 95% confidence intervals, so a small change is not
   mistaken for a real one.
2. Calibration (Brier score, expected calibration error, reliability table). The
   probabilities feed the "revenue at risk" number, so they must mean what they say.
3. Slice metrics by contract, internet service and payment method, to catch a model
   that is good on average but poor for one group of customers.
4. A fresh population (new random seed) to check that the score holds on customers
   the model has never seen, plus the population stability index (PSI) of every
   feature: the same drift statistic you would watch in production.
5. Business value: what a retention campaign that follows the model earns,
   compared with calling nobody, calling everyone, or calling at random.

Usage: python -m churn_radar.evaluate [--out reports]
Exits with code 1 if any quality gate fails.
"""

import argparse
import json
import sys
from pathlib import Path

import numpy as np
import pandas as pd
from sklearn.metrics import average_precision_score, brier_score_loss, f1_score, recall_score, roc_auc_score
from sklearn.model_selection import train_test_split

from churn_radar.data import CATEGORICAL, NUMERIC, TARGET, generate
from churn_radar.model import FEATURES, train

# Quality gates: the build fails if the model falls below any of these.
GATES = {
    "test_roc_auc_min": 0.80,
    "ece_max": 0.05,
    "fresh_population_auc_drop_max": 0.03,
    "worst_slice_auc_min": 0.70,
    "max_feature_psi": 0.10,
}

# Business assumptions for the campaign simulation, stated so they can be challenged.
OFFER_COST = 20.0  # cost of one retention offer (discount + agent time), $
SAVE_RATE = 0.30  # share of would-be churners an offer keeps
MONTHS_OF_VALUE = 12  # a saved customer is worth this many months of their bill


def bootstrap_ci(y, p, threshold, n=1000, seed=0) -> dict:
    rng = np.random.default_rng(seed)
    y, p = np.asarray(y), np.asarray(p)
    stats = {"roc_auc": [], "pr_auc": [], "recall": [], "f1": []}
    for _ in range(n):
        i = rng.integers(0, len(y), len(y))
        if y[i].min() == y[i].max():
            continue
        pred = (p[i] >= threshold).astype(int)
        stats["roc_auc"].append(roc_auc_score(y[i], p[i]))
        stats["pr_auc"].append(average_precision_score(y[i], p[i]))
        stats["recall"].append(recall_score(y[i], pred))
        stats["f1"].append(f1_score(y[i], pred))
    return {
        k: [round(float(np.percentile(v, 2.5)), 4), round(float(np.percentile(v, 97.5)), 4)] for k, v in stats.items()
    }


def calibration(y, p, bins=10) -> tuple[float, list]:
    y, p = np.asarray(y), np.asarray(p)
    edges = np.linspace(0, 1, bins + 1)
    idx = np.clip(np.digitize(p, edges) - 1, 0, bins - 1)
    table, ece = [], 0.0
    for b in range(bins):
        m = idx == b
        if not m.any():
            continue
        predicted, observed = float(p[m].mean()), float(y[m].mean())
        ece += m.mean() * abs(predicted - observed)
        table.append(
            {
                "bin": f"{edges[b]:.1f}-{edges[b + 1]:.1f}",
                "n": int(m.sum()),
                "predicted": round(predicted, 3),
                "observed": round(observed, 3),
            }
        )
    return round(float(ece), 4), table


def psi(expected: pd.Series, actual: pd.Series, bins=10) -> float:
    """Population stability index. < 0.1 stable, 0.1-0.25 watch, > 0.25 drifted."""
    if expected.dtype == object or str(expected.dtype) == "category" or expected.dtype == "string":
        cats = sorted(set(expected) | set(actual))
        e = expected.value_counts(normalize=True).reindex(cats, fill_value=0).to_numpy()
        a = actual.value_counts(normalize=True).reindex(cats, fill_value=0).to_numpy()
    else:
        edges = np.unique(np.quantile(expected, np.linspace(0, 1, bins + 1)))
        edges[0], edges[-1] = -np.inf, np.inf
        e = np.histogram(expected, edges)[0] / len(expected)
        a = np.histogram(actual, edges)[0] / len(actual)
    e, a = np.clip(e, 1e-4, None), np.clip(a, 1e-4, None)
    return round(float(np.sum((a - e) * np.log(a / e))), 4)


def slices(test: pd.DataFrame, p, threshold) -> list:
    rows = []
    for col in ["contract", "internet_service", "payment_method"]:
        for value, g in test.assign(p=p).groupby(col):
            if g[TARGET].nunique() < 2:
                continue
            rows.append(
                {
                    "slice": f"{col} = {value}",
                    "n": len(g),
                    "churn_rate": round(float(g[TARGET].mean()), 3),
                    "roc_auc": round(float(roc_auc_score(g[TARGET], g["p"])), 3),
                    "recall": round(float(recall_score(g[TARGET], (g["p"] >= threshold).astype(int))), 3),
                }
            )
    return rows


def campaign_value(test: pd.DataFrame, p, threshold, seed=0) -> dict:
    """Net $ of sending an offer to a chosen set of customers, on the test set."""
    y = test[TARGET].to_numpy()
    value = test["monthly_charges"].to_numpy() * MONTHS_OF_VALUE

    def net(mask) -> dict:
        saved = SAVE_RATE * (y[mask] * value[mask]).sum()
        cost = OFFER_COST * mask.sum()
        return {"contacted": int(mask.sum()), "net_value": round(float(saved - cost), 0)}

    rng = np.random.default_rng(seed)
    model_mask = p >= threshold
    random_mask = np.zeros(len(y), bool)
    random_mask[rng.choice(len(y), model_mask.sum(), replace=False)] = True
    sweep = {round(float(c), 2): net(p >= c)["net_value"] for c in np.arange(0.02, 0.96, 0.01)}
    best_cut = max(sweep, key=sweep.get)
    return {
        "assumptions": {"offer_cost": OFFER_COST, "save_rate": SAVE_RATE, "months_of_value": MONTHS_OF_VALUE},
        "model": net(model_mask),
        "profit_optimal": {**net(p >= best_cut), "threshold": best_cut},
        "random_same_size": net(random_mask),
        "everyone": net(np.ones(len(y), bool)),
        "nobody": {"contacted": 0, "net_value": 0.0},
    }


def evaluate(seed: int = 42, fresh_seed: int = 7) -> dict:
    df = generate(seed=seed)
    pipe, report = train(df, seed)
    _, test = train_test_split(df, test_size=0.2, stratify=df[TARGET], random_state=seed)  # same split as train()
    p = pipe.predict_proba(test[FEATURES])[:, 1]
    t = report.threshold

    ece, reliability = calibration(test[TARGET], p)
    fresh = generate(seed=fresh_seed)
    fresh_auc = round(float(roc_auc_score(fresh[TARGET], pipe.predict_proba(fresh[FEATURES])[:, 1])), 4)
    drift = {c: psi(df[c], fresh[c]) for c in NUMERIC + CATEGORICAL}
    slice_rows = slices(test, p, t)

    result = {
        "model": report.best_model,
        "threshold": t,
        "test": report.test,
        "test_ci95": bootstrap_ci(test[TARGET], p, t),
        "brier": round(float(brier_score_loss(test[TARGET], p)), 4),
        "ece": ece,
        "reliability": reliability,
        "slices": slice_rows,
        "fresh_population": {
            "seed": fresh_seed,
            "roc_auc": fresh_auc,
            "drop": round(report.test["roc_auc"] - fresh_auc, 4),
        },
        "feature_psi": drift,
        "campaign": campaign_value(test, p, t),
    }
    checks = {
        "test_roc_auc_min": report.test["roc_auc"] >= GATES["test_roc_auc_min"],
        "ece_max": ece <= GATES["ece_max"],
        "fresh_population_auc_drop_max": result["fresh_population"]["drop"] <= GATES["fresh_population_auc_drop_max"],
        "worst_slice_auc_min": min(r["roc_auc"] for r in slice_rows) >= GATES["worst_slice_auc_min"],
        "max_feature_psi": max(drift.values()) <= GATES["max_feature_psi"],
    }
    result["gates"] = {k: {"threshold": GATES[k], "passed": bool(v)} for k, v in checks.items()}
    result["passed"] = all(checks.values())
    return result


def to_markdown(r: dict) -> str:
    t, ci = r["test"], r["test_ci95"]
    lines = [
        "# Churn Radar: evaluation report",
        "",
        "Generated by `python -m churn_radar.evaluate`. CI runs it on every push and fails the build if a gate fails.",
        "",
        f"**Model:** {r['model']} · **decision threshold:** {r['threshold']:.2f} · **result:** {'all gates passed ✅' if r['passed'] else 'GATE FAILED ❌'}",
        "",
        "## Quality gates",
        "",
        "| Gate | Limit | Passed |",
        "| --- | --- | --- |",
    ]
    lines += [f"| {k} | {v['threshold']} | {'✅' if v['passed'] else '❌'} |" for k, v in r["gates"].items()]
    lines += [
        "",
        "## Test metrics with 95% bootstrap intervals",
        "",
        "| Metric | Value | 95% CI |",
        "| --- | --- | --- |",
    ]
    for k in ["roc_auc", "pr_auc", "recall", "f1"]:
        lines.append(f"| {k} | {t[k]:.3f} | {ci[k][0]:.3f} to {ci[k][1]:.3f} |")
    lines.append(f"| precision | {t['precision']:.3f} | |")
    lines += [
        "",
        "## Calibration",
        "",
        f"Brier score **{r['brier']:.3f}**, expected calibration error **{r['ece']:.3f}** (a predicted 40% should mean about 40% of those customers churn).",
        "",
        "| Predicted bin | Customers | Mean predicted | Observed churn |",
        "| --- | --- | --- | --- |",
    ]
    lines += [f"| {b['bin']} | {b['n']} | {b['predicted']:.2f} | {b['observed']:.2f} |" for b in r["reliability"]]
    lines += [
        "",
        "## Slices",
        "",
        "| Slice | Customers | Churn rate | ROC-AUC | Recall |",
        "| --- | --- | --- | --- | --- |",
    ]
    lines += [
        f"| {s['slice']} | {s['n']} | {s['churn_rate']:.0%} | {s['roc_auc']:.3f} | {s['recall']:.3f} |"
        for s in r["slices"]
    ]
    f = r["fresh_population"]
    lines += [
        "",
        "## Fresh population and drift",
        "",
        f"On 7,000 brand-new customers (seed {f['seed']}) ROC-AUC is **{f['roc_auc']:.3f}**, a drop of {f['drop']:+.3f} from the test set.",
        "",
        "Population stability index per feature (under 0.1 is stable):",
        "",
        "| Feature | PSI |",
        "| --- | --- |",
    ]
    lines += [f"| {k} | {v:.3f} |" for k, v in sorted(r["feature_psi"].items(), key=lambda kv: -kv[1])]
    c = r["campaign"]
    a = c["assumptions"]
    lines += [
        "",
        "## Business value of a retention campaign (test set)",
        "",
        f"Assumptions: an offer costs ${a['offer_cost']:.0f}, keeps {a['save_rate']:.0%} of customers who would have left, "
        f"and a kept customer is worth {a['months_of_value']} months of their bill.",
        "",
        "| Who gets the offer | Contacted | Net value |",
        "| --- | --- | --- |",
    ]
    names = {
        "model": f"Customers the model flags (threshold {r['threshold']:.2f})",
        "profit_optimal": f"Model, profit-optimal threshold ({c['profit_optimal']['threshold']:.2f})",
        "random_same_size": "Same number, picked at random",
        "everyone": "Everyone",
        "nobody": "Nobody",
    }
    lines += [f"| {names[k]} | {c[k]['contacted']:,} | ${c[k]['net_value']:,.0f} |" for k in names]
    m, e = c["model"], c["everyone"]
    lines += [
        "",
        f"The model's list earns {m['net_value'] / c['random_same_size']['net_value']:.1f}x what a random list of the same size earns, "
        f"and reaches {m['net_value'] / e['net_value']:.0%} of the value of calling everyone with "
        f"{m['contacted'] / e['contacted']:.0%} of the calls. Because an offer here is cheap next to a year of revenue, "
        "the profit-optimal threshold sits below the F1 threshold the app uses: if call-centre capacity is not the limit, "
        "lower the threshold. That is a business choice, so the report shows both.",
    ]
    return "\n".join(lines) + "\n"


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--out", type=Path, default=Path("reports"))
    args = parser.parse_args()
    result = evaluate()
    args.out.mkdir(parents=True, exist_ok=True)
    (args.out / "evaluation.json").write_text(json.dumps(result, indent=2))
    (args.out / "evaluation.md").write_text(to_markdown(result))
    for k, v in result["gates"].items():
        print(f"{'PASS' if v['passed'] else 'FAIL'}  {k} (limit {v['threshold']})")
    print(f"Report written to {args.out / 'evaluation.md'}")
    sys.exit(0 if result["passed"] else 1)


if __name__ == "__main__":
    main()
