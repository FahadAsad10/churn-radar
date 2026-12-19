import numpy as np
import pandas as pd

from churn_radar.evaluate import calibration, evaluate, psi


def test_psi_is_zero_for_identical_and_large_for_shifted():
    rng = np.random.default_rng(0)
    a = pd.Series(rng.normal(0, 1, 5000))
    assert psi(a, a) < 0.01
    assert psi(a, a + 1.5) > 0.25
    cats = pd.Series(["x"] * 50 + ["y"] * 50)
    assert psi(cats, pd.Series(["x"] * 90 + ["y"] * 10)) > 0.25


def test_perfectly_calibrated_scores_have_low_ece():
    rng = np.random.default_rng(1)
    p = rng.uniform(0, 1, 20000)
    y = rng.uniform(0, 1, 20000) < p
    ece, table = calibration(y, p)
    assert ece < 0.02
    assert len(table) == 10


def test_quality_gates_pass_and_model_beats_random_campaign():
    r = evaluate()
    assert r["passed"], r["gates"]
    assert r["campaign"]["model"]["net_value"] > r["campaign"]["random_same_size"]["net_value"]
    lo, hi = r["test_ci95"]["roc_auc"]
    assert lo <= r["test"]["roc_auc"] <= hi
