"""Structured app events, one JSON object per line on stdout.

In production the container's stdout goes to CloudWatch Logs (Docker's awslogs
driver), where metric filters turn these lines into metrics: predictions served,
high-risk predictions, batch rows scored and app errors. Locally they simply
print to the terminal.
"""

import json
import sys
import time


def log_event(event: str, **fields) -> None:
    record = {"ts": round(time.time(), 3), "event": event, **fields}
    print(json.dumps(record, default=str), file=sys.stdout, flush=True)
