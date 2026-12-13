#!/usr/bin/env python3
"""Collect cache-and-warning evidence from build-cuda.yml runs.

Why this tool exists
--------------------
`build-cuda.yml` has no `pull_request` trigger (it runs on `schedule` and
`workflow_dispatch`), so a change to its cache steps has no CI proof on the PR
itself. The accepted procedure is a throwaway branch that injects a failure at
one chosen point, one `workflow_dispatch` run per matrix slice, and then a
measurement over the run. This tool is that measurement.

It answers four questions per job, from the platform and not from memory:

1. Did the deprecation warning appear? Counted from the RAW job log by the exact
   annotation text, because the annotations API is empty for some of these runs.
2. What did each cache step do (`Cache saved with key:`, `Cache restored from
   key`, `Cache not found for input keys`), and which cache keys are involved.
3. What annotations does the platform attach to the job.
4. Which step got which status, so a "skipped" save is visible as a skipped save.

Two routes are load-bearing and are the reason this is a script and not one
`gh run view` call:

- `gh run view --job <id> --log` refuses while the run is in progress ("logs will
  be available when it is complete"), even for a job that already finished. The
  per-job route `gh api repos/<r>/actions/jobs/<id>/logs` answers during the run,
  and needs `--allow-escape-sequences` because the log carries ANSI codes.
- Annotations: `.../actions/runs/<id>/jobs` returns `.output.annotations[] = []`
  on valid runs. The live route is `.../check-runs/<job_id>/annotations`.

Marker hygiene (measured, do not loosen): the census marker must be the full
annotation text. The short substring `save-always` also matches the branch name
`fix/cache-save-always` in the `git fetch` output of the `check-forks` job
(run 49169775070, job 151257629587: 1 false hit at 0 annotations).

Usage
-----
    scripts/ci-cache-evidence.py [options] RUN_ID [RUN_ID ...]

    --repo owner/name   default: tayuLuc/yet-another-llama.cpp-cuda-fork
    --out DIR           where to write evidence_<run>.json
                        default: a fresh mkdtemp directory

Requires the `gh` CLI, authenticated for the target repo.

Exit codes
----------
    0  every requested job log was fetched and counted
    1  at least one job log could not be fetched (the zero counts for that job
       are NOT evidence of zero warnings - the tool refuses to report clean)
    2  the run itself could not be read (bad id, no permission, gh failure)

Provenance: first use was the review of PR #8 (cache `save-always` deprecation
split); the two acceptance runs are 49169775070 (forks=vanilla) and
49169787267 (forks=basalt). Promoted to `scripts/` on its second use.
"""

from __future__ import annotations

import argparse
import json
import pathlib
import subprocess
import sys
import tempfile

DEFAULT_REPO = "tayuLuc/yet-another-llama.cpp-cuda-fork"

# Markers counted as plain substrings in the raw job log. Each one is the full
# platform message, not a fragment - see the marker-hygiene note in the docstring.
MARKERS = [
    "Input 'save-always' has been deprecated",
    "##[warning]",
    "##[error]",
    "Cache saved with key:",
    "Cache restored from key",
    "Cache not found for input keys",
    "Cache hit for restore-key",
    "Cache Size:",
    "Sent ",
    "Run actions/cache",
    "Cacheable calls:",
    "Hits:",
    "Misses:",
]

# Step-name prefixes worth printing verbatim: the cache pair and the steps that
# decide its guards.
STEP_PREFIX = ("Restore", "Save", "Publish", "Write", "Probe")


def gh(api_path: str) -> tuple[int, object]:
    """Run one `gh api` call. Returns (rc, parsed body or raw text)."""
    proc = subprocess.run(
        ["gh", "api", api_path], capture_output=True, text=True, check=False
    )
    if proc.returncode != 0:
        return proc.returncode, proc.stderr.strip()[:400]
    try:
        return 0, json.loads(proc.stdout)
    except json.JSONDecodeError:
        return 0, proc.stdout


def job_log(repo: str, job_id: int) -> tuple[int, list[str]]:
    """Fetch one job's raw log. Non-zero rc means "no data", never "no findings"."""
    proc = subprocess.run(
        ["gh", "api", "--allow-escape-sequences",
         f"repos/{repo}/actions/jobs/{job_id}/logs"],
        capture_output=True, text=True, errors="replace", check=False,
    )
    if proc.returncode != 0:
        return proc.returncode, []
    return 0, proc.stdout.splitlines()


def collect_run(repo: str, run_id: str) -> dict:
    """Build the evidence record for one run."""
    result: dict = {"run_id": run_id, "repo": repo, "jobs": []}
    rc, body = gh(f"repos/{repo}/actions/runs/{run_id}/jobs")
    if rc != 0:
        result["run_error"] = body
        return result
    for job in body.get("jobs", []):
        job_id = job.get("database_id") or job.get("id")
        entry: dict = {
            "id": job_id,
            "name": job.get("name"),
            "status": job.get("status"),
            "conclusion": job.get("conclusion"),
            "steps": [
                {"name": s.get("name"), "status": s.get("status"),
                 "conclusion": s.get("conclusion")}
                for s in job.get("steps", [])
            ],
        }
        arc, ann = gh(f"repos/{repo}/check-runs/{job_id}/annotations")
        if arc == 0 and isinstance(ann, list):
            entry["annotations_count"] = len(ann)
            entry["annotations"] = [
                {"level": a.get("annotation_level"),
                 "message": (a.get("message") or "")[:200]}
                for a in ann
            ]
        else:
            entry["annotations_error"] = ann if arc else "not a list"

        log_rc, lines = job_log(repo, job_id)
        entry["log_rc"] = log_rc
        entry["log_lines"] = len(lines)
        entry["marker_counts"] = {m: sum(1 for l in lines if m in l) for m in MARKERS}
        entry["marker_hits"] = {
            m: [l[-200:] for l in lines if m in l][:12]
            for m in ("Cache saved with key:", "Cache restored from key",
                      "Cache not found for input keys",
                      "Input 'save-always' has been deprecated", "##[warning]")
        }
        result["jobs"].append(entry)
    return result


def report(result: dict) -> int:
    """Print the human summary. Returns 1 if any job log was missing."""
    print(f"=== run {result['run_id']} ===")
    if "run_error" in result:
        print(f"  RUN UNREADABLE: {result['run_error']}")
        return 2
    missing = 0
    for job in result["jobs"]:
        counts = job.get("marker_counts", {})
        print(f"  job {job['id']} [{job['status']}/{job['conclusion']}] "
              f"{(job['name'] or '')[:66]}")
        print(f"    annotations={job.get('annotations_count', job.get('annotations_error'))}"
              f"  log_lines={job.get('log_lines')}  log_rc={job.get('log_rc')}")
        if job.get("log_rc"):
            missing += 1
            print("    LOG UNAVAILABLE - the zero counts below are not evidence")
        dep_key = "Input 'save-always' has been deprecated"
        print(f"    deprecation={counts.get(dep_key, 0)}"
              f"  warning={counts.get('##[warning]', 0)}  error={counts.get('##[error]', 0)}"
              f"  saved={counts.get('Cache saved with key:', 0)}"
              f"  restored={counts.get('Cache restored from key', 0)}"
              f"  notfound={counts.get('Cache not found for input keys', 0)}")
        for step in job["steps"]:
            name = step["name"] or ""
            if name.startswith(STEP_PREFIX):
                print(f"      step[{step['status']}/{step['conclusion']}] {name}")
        for hit in job.get("marker_hits", {}).get("Cache saved with key:", []):
            print(f"      SAVED> {hit[-130:]}")
    return 1 if missing else 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Collect cache and warning evidence from build-cuda.yml runs.")
    parser.add_argument("run_ids", nargs="+", metavar="RUN_ID")
    parser.add_argument("--repo", default=DEFAULT_REPO)
    parser.add_argument("--out", default=None,
                        help="directory for evidence_<run>.json "
                             "(default: a new temp directory)")
    args = parser.parse_args(argv)

    out = pathlib.Path(args.out) if args.out else pathlib.Path(
        tempfile.mkdtemp(prefix="ci-cache-evidence-"))
    out.mkdir(parents=True, exist_ok=True)

    worst = 0
    for run_id in args.run_ids:
        result = collect_run(args.repo, run_id)
        (out / f"evidence_{run_id}.json").write_text(json.dumps(result, indent=1))
        print(f"evidence written: {out / f'evidence_{run_id}.json'}")
        worst = max(worst, report(result))
    return worst


if __name__ == "__main__":
    sys.exit(main())
