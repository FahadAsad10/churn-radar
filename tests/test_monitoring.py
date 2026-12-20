import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "monitoring"))
from check import incidents, render, uptime  # noqa: E402


def h(ts, ok, ms=100.0):
    latency = ms if ok else None
    return {"ts": ts, "url": "u", "ok": ok, "latency_ms": latency, "page_ms": 1, "websocket": ok}


def test_uptime_and_incidents():
    hist = [h(0, True), h(900, False), h(1800, False), h(2700, True), h(3600, False)]
    assert uptime(hist, 10_000, 3600) == 40.0
    assert incidents(hist) == [(3600, None), (900, 2700)]


def test_status_page_mentions_state_and_chart():
    page = render([h(0, True), h(900, True, 120)], "https://example.hf.space", 900)
    assert "Operational" in page
    assert "xychart-beta" in page
    assert "None. 🎉" in page
