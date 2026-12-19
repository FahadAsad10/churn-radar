"""Deploy the app to a Hugging Face Space (Docker SDK) and wait until it is running.

Free CPU Spaces need only a Hugging Face account: no card, no cloud subscription.
Used by .github/workflows/deploy-hf.yml; also works from a laptop:

    HF_TOKEN=hf_xxx python deploy/huggingface/push.py [--space your-hf-name/churn-radar]

Prints the public URL on the last line.
"""

import argparse
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

from huggingface_hub import HfApi

ROOT = Path(__file__).resolve().parents[2]
FILES = ["Dockerfile", "requirements.txt", "app.py", "churn_radar", ".streamlit", "LICENSE"]

SPACE_README = """---
title: Churn Radar
emoji: 📡
colorFrom: indigo
colorTo: gray
sdk: docker
app_port: 8501
pinned: false
license: mit
short_description: Predict which customers will churn and what keeps them
---

# Churn Radar

Predicts which subscription customers are about to cancel, explains why, and ranks the retention levers.
Deployed automatically from [GitHub](https://github.com/{github_repo}) (commit `{sha}`) after the model passes
its evaluation quality gates. Uptime and latency are monitored from GitHub Actions.
"""


def space_url(space_id: str) -> str:
    return "https://" + re.sub(r"[^a-z0-9-]", "-", space_id.lower().replace("/", "-")) + ".hf.space"


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--space", help="owner/name of the Space (default: <your HF username>/churn-radar)")
    parser.add_argument("--github-repo", default=os.environ.get("GITHUB_REPOSITORY", "FahadAsad10/churn-radar"))
    parser.add_argument("--timeout", type=int, default=1200, help="seconds to wait for the build")
    args = parser.parse_args()

    api = HfApi(token=os.environ["HF_TOKEN"])
    args.space = args.space or f"{api.whoami()['name']}/churn-radar"
    git = subprocess.run(["git", "rev-parse", "--short", "HEAD"], cwd=ROOT, capture_output=True, text=True)
    sha = git.stdout.strip()

    api.create_repo(args.space, repo_type="space", space_sdk="docker", private=False, exist_ok=True)
    with tempfile.TemporaryDirectory() as tmp:
        for name in FILES:
            src = ROOT / name
            if src.is_dir():
                shutil.copytree(src, Path(tmp) / name, ignore=shutil.ignore_patterns("__pycache__"))
            else:
                shutil.copy2(src, Path(tmp) / name)
        (Path(tmp) / "README.md").write_text(SPACE_README.format(github_repo=args.github_repo, sha=sha or "local"))
        commit = api.upload_folder(
            repo_id=args.space,
            repo_type="space",
            folder_path=tmp,
            commit_message=f"Deploy {sha} from GitHub",
            delete_patterns="*",  # mirror exactly: drop files that no longer exist
        )
    print(f"Pushed {commit.oid[:8]} to https://huggingface.co/spaces/{args.space}")

    deadline = time.time() + args.timeout
    stage = None
    while time.time() < deadline:
        runtime = api.get_space_runtime(args.space)
        if runtime.stage != stage:
            stage = runtime.stage
            print(f"  stage: {stage}")
        running_sha = (runtime.raw.get("sha") or "") if isinstance(runtime.raw, dict) else ""
        if stage == "RUNNING" and (not running_sha or running_sha == commit.oid):
            print(space_url(args.space))
            return
        if stage in ("BUILD_ERROR", "RUNTIME_ERROR", "CONFIG_ERROR"):
            sys.exit(f"Space failed: {stage}. Logs: https://huggingface.co/spaces/{args.space}?logs=build")
        time.sleep(15)
    sys.exit(f"Timed out waiting for the Space (last stage {stage})")


if __name__ == "__main__":
    main()
