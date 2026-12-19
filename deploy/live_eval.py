"""Evaluate the live deployment from the outside, against service-level objectives.

Checks that matter for a Streamlit app behind CloudFront:
  * the health endpoint and the page answer, with success rate and p50/p95/p99 latency
    under concurrent load
  * HTTP redirects to HTTPS
  * the websocket the dashboard runs on (/_stcore/stream) upgrades through the CDN;
    without it the page loads but stays blank

Standard library only, so it runs anywhere (CloudShell, CI, a laptop).

Usage: python deploy/live_eval.py https://xxxx.cloudfront.net [--requests 200] [--concurrency 10] [--out reports]
Exits with code 1 if an objective is missed.
"""

import argparse
import base64
import json
import os
import socket
import ssl
import statistics
import time
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from urllib.parse import urlparse

SSL_CONTEXT = ssl.create_default_context()
SLO = {"success_rate_min": 0.99, "health_p95_ms_max": 800, "page_p95_ms_max": 1500}


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


def timed_get(url: str) -> tuple[bool, float]:
    start = time.perf_counter()
    try:
        req = urllib.request.Request(url, headers={"User-Agent": "churn-radar-live-eval"})
        with urllib.request.urlopen(req, timeout=15, context=SSL_CONTEXT) as r:
            ok = r.status == 200 and len(r.read()) > 0
    except (urllib.error.URLError, TimeoutError, ConnectionError):
        ok = False
    return ok, (time.perf_counter() - start) * 1000


def load(url: str, n: int, concurrency: int) -> dict:
    with ThreadPoolExecutor(concurrency) as pool:
        results = list(pool.map(timed_get, [url] * n))
    ms = sorted(m for ok, m in results if ok)
    q = statistics.quantiles(ms, n=100) if len(ms) >= 2 else [ms[0] if ms else float("nan")] * 99
    return {
        "url": url,
        "requests": n,
        "success_rate": round(len(ms) / n, 4),
        "p50_ms": round(q[49], 1),
        "p95_ms": round(q[94], 1),
        "p99_ms": round(q[98], 1),
    }


def redirects_to_https(base: str) -> bool | None:
    parsed = urlparse(base)
    if parsed.scheme != "https":
        return None
    try:
        urllib.request.build_opener(NoRedirect).open(f"http://{parsed.hostname}/", timeout=10)
    except urllib.error.HTTPError as err:
        return err.code in (301, 302, 307, 308) and err.headers.get("Location", "").startswith("https://")
    except urllib.error.URLError:
        return False
    return False


def websocket_upgrades(base: str) -> bool:
    """Raw websocket handshake on Streamlit's stream endpoint: expect 101 Switching Protocols."""
    parsed = urlparse(base)
    secure = parsed.scheme == "https"
    port = parsed.port or (443 if secure else 80)
    key = base64.b64encode(os.urandom(16)).decode()
    request = (
        f"GET /_stcore/stream HTTP/1.1\r\nHost: {parsed.hostname}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
        f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Protocol: streamlit\r\n"
        f"Origin: {parsed.scheme}://{parsed.netloc}\r\nUser-Agent: churn-radar-live-eval\r\n\r\n"
    )
    try:
        sock = socket.create_connection((parsed.hostname, port), timeout=10)
        if secure:
            sock = SSL_CONTEXT.wrap_socket(sock, server_hostname=parsed.hostname)
        with sock:
            sock.sendall(request.encode())
            status_line = sock.recv(1024).split(b"\r\n", 1)[0].decode(errors="replace")
    except OSError:
        return False
    return " 101 " in f"{status_line} "


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("url")
    parser.add_argument("--requests", type=int, default=200)
    parser.add_argument("--concurrency", type=int, default=10)
    parser.add_argument("--out", type=Path)
    parser.add_argument("--insecure", action="store_true", help="skip TLS verification (local tests only)")
    args = parser.parse_args()
    if args.insecure:
        SSL_CONTEXT.check_hostname = False
        SSL_CONTEXT.verify_mode = ssl.CERT_NONE
    base = args.url.rstrip("/")

    health = load(f"{base}/_stcore/health", args.requests, args.concurrency)
    page = load(f"{base}/", max(20, args.requests // 4), args.concurrency)
    https = redirects_to_https(base)
    ws = websocket_upgrades(base)

    checks = {
        "health success rate >= 99%": health["success_rate"] >= SLO["success_rate_min"],
        "page success rate >= 99%": page["success_rate"] >= SLO["success_rate_min"],
        f"health p95 <= {SLO['health_p95_ms_max']} ms": health["p95_ms"] <= SLO["health_p95_ms_max"],
        f"page p95 <= {SLO['page_p95_ms_max']} ms": page["p95_ms"] <= SLO["page_p95_ms_max"],
        "websocket upgrades (dashboard can render)": ws,
    }
    if https is not None:
        checks["http redirects to https"] = https

    result = {
        "target": base,
        "when": time.strftime("%Y-%m-%d %H:%M UTC", time.gmtime()),
        "health": health,
        "page": page,
        "checks": checks,
        "passed": all(checks.values()),
    }
    for name, ok in checks.items():
        print(f"{'PASS' if ok else 'FAIL'}  {name}")
    for label, r in (("health", health), ("page", page)):
        print(
            f"{label:<7} {r['requests']} requests, {r['success_rate']:.1%} ok, "
            f"p50 {r['p50_ms']} ms, p95 {r['p95_ms']} ms, p99 {r['p99_ms']} ms"
        )
    if args.out:
        args.out.mkdir(parents=True, exist_ok=True)
        (args.out / "live-eval.json").write_text(json.dumps(result, indent=2))
    raise SystemExit(0 if result["passed"] else 1)


if __name__ == "__main__":
    main()
