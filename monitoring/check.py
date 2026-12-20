"""One uptime check, run every 15 minutes by .github/workflows/monitor.yml.

It probes the live app from outside (health endpoint latency, page load, websocket),
appends the result to a 7-day history, and writes the public status page:

  status/history.json        every check, newest last
  status/STATUS.md           uptime, latency chart, recent incidents (GitHub renders it)
  status/uptime.json         shields.io endpoint badge
  status/latency.json        shields.io endpoint badge

It prints `down=true|false` and `streak=<consecutive failures>` for the workflow, which
opens a GitHub issue (an email alert) after 2 failed checks in a row and closes it on recovery.

Standard library only.
Usage: python monitoring/check.py https://app-url [--status-dir status]
"""

import argparse
import json
import sys
import time
from datetime import UTC, datetime
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "deploy"))
from live_eval import timed_get, websocket_upgrades  # noqa: E402

KEEP_SECONDS = 7 * 24 * 3600
PROBES = 5


def probe(base: str) -> dict:
    timed_get(f"{base}/_stcore/health")  # wake-up request; a sleeping Space answers slowly once
    results = [timed_get(f"{base}/_stcore/health") for _ in range(PROBES)]
    page_ok, page_ms = timed_get(f"{base}/")
    ws = websocket_upgrades(base)
    oks = [ms for ok, ms in results if ok]
    healthy = len(oks) >= PROBES - 1 and page_ok and ws
    return {
        "ts": int(time.time()),
        "url": base,
        "ok": healthy,
        "health_ok": f"{len(oks)}/{PROBES}",
        "latency_ms": round(sorted(oks)[len(oks) // 2], 1) if oks else None,
        "page_ms": round(page_ms, 1) if page_ok else None,
        "websocket": ws,
    }


def uptime(history: list, seconds: int, now: int) -> float | None:
    window = [h for h in history if h["ts"] >= now - seconds]
    return round(100 * sum(h["ok"] for h in window) / len(window), 2) if window else None


def incidents(history: list) -> list:
    """Contiguous runs of failed checks, newest first."""
    runs, start = [], None
    for prev, h in zip([None, *history], history, strict=False):
        if not h["ok"] and (prev is None or prev["ok"]):
            start = h["ts"]
        if h["ok"] and prev is not None and not prev["ok"] and start:
            runs.append((start, h["ts"]))
            start = None
    if start:
        runs.append((start, None))
    return runs[::-1]


def fmt(ts: int) -> str:
    return datetime.fromtimestamp(ts, UTC).strftime("%Y-%m-%d %H:%M UTC")


def badge(label: str, message: str, color: str) -> str:
    return json.dumps({"schemaVersion": 1, "label": label, "message": message, "color": color})


def render(history: list, url: str, now: int) -> str:
    last = history[-1]
    u24, u7 = uptime(history, 86400, now), uptime(history, KEEP_SECONDS, now)
    recent = [h for h in history[-48:] if h["latency_ms"] is not None]
    lat = [h["latency_ms"] for h in recent]
    p95 = sorted(lat)[int(0.95 * (len(lat) - 1))] if lat else None
    lines = [
        "# Churn Radar status",
        "",
        f"**{'🟢 Operational' if last['ok'] else '🔴 Down'}** · {url} · last check {fmt(last['ts'])}",
        "",
        "Checked every 15 minutes from GitHub Actions: 5 health requests, a page load "
        "and the websocket the dashboard runs on.",
        "",
        "| Uptime 24 h | Uptime 7 days | Median response (last check) | p95 response (last 12 h) | Checks recorded |",
        "| --- | --- | --- | --- | --- |",
        f"| {u24}% | {u7}% | {last['latency_ms'] or '-'} ms | {p95 or '-'} ms | {len(history)} |",
        "",
    ]
    if len(recent) >= 2:
        labels = ", ".join(f'"{datetime.fromtimestamp(h["ts"], UTC):%H:%M}"' for h in recent)
        values = ", ".join(str(h["latency_ms"]) for h in recent)
        top = int(max(lat) * 1.2) + 1
        lines += [
            "```mermaid",
            "xychart-beta",
            '  title "Health check response time, last 12 hours (ms, UTC)"',
            f"  x-axis [{labels}]",
            f'  y-axis "ms" 0 --> {top}',
            f"  line [{values}]",
            "```",
            "",
        ]
    lines += ["## Incidents (last 7 days)", ""]
    runs = incidents(history)
    if not runs:
        lines.append("None. 🎉")
    else:
        lines += ["| Started | Resolved | Duration |", "| --- | --- | --- |"]
        for start, end in runs[:20]:
            duration = f"{round(((end or now) - start) / 60)} min" + ("" if end else " (ongoing)")
            lines.append(f"| {fmt(start)} | {fmt(end) if end else '-'} | {duration} |")
    return "\n".join(lines) + "\n"


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("url")
    parser.add_argument("--status-dir", type=Path, default=Path("status"))
    args = parser.parse_args()
    url = args.url.rstrip("/")

    args.status_dir.mkdir(parents=True, exist_ok=True)
    hist_file = args.status_dir / "history.json"
    history = json.loads(hist_file.read_text()) if hist_file.exists() else []
    result = probe(url)
    now = result["ts"]
    # A new target starts a fresh history: old checks were of a different deployment
    history = [h for h in history if h["ts"] >= now - KEEP_SECONDS and h.get("url") == url] + [result]

    hist_file.write_text(json.dumps(history))
    (args.status_dir / "STATUS.md").write_text(render(history, url, now))
    u24 = uptime(history, 86400, now)
    color = "brightgreen" if u24 >= 99.5 else "yellow" if u24 >= 97 else "red"
    (args.status_dir / "uptime.json").write_text(badge("uptime 24h", f"{u24}%", color))
    ms = result["latency_ms"]
    (args.status_dir / "latency.json").write_text(
        badge("response", f"{ms:.0f} ms" if ms else "down", "blue" if ms else "red")
    )

    streak = 0
    for h in reversed(history):
        if h["ok"]:
            break
        streak += 1
    print(json.dumps(result))
    print(f"down={'true' if not result['ok'] else 'false'}")
    print(f"streak={streak}")


if __name__ == "__main__":
    main()
