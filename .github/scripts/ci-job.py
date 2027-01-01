#!/usr/bin/env python3
"""Prints one job of ci.yml as a bash script, so that preflight.sh runs the same commands as GitHub.

  .github/scripts/ci-job.py <job>

The script needs RUNNER_TEMP, GITHUB_SHA, a checkout in the current folder, and the Go of relay/go.mod in the PATH.
It stops here at each thing in ci.yml that it does not know: a wrong guess would make a green result worthless.
preflight.sh has a time limit for the whole job, so the limits of the steps do not count. It needs PyYAML.
"""
import re
import shlex
import sys
from pathlib import Path

import yaml

# These actions have a stand-in in preflight.sh.
ACTIONS = ("actions/checkout", "actions/setup-go")
# What GitHub puts in place of an expression. The text goes between double quotes.
VALUES = {
    "runner.temp": "$RUNNER_TEMP",
    "github.event_name == 'schedule' && '5m' || '20s'": "20s",
}


def stop(text):
    sys.exit(f"ci-job.py: {text}")


def value(text, values):
    """A value of env as a bash word."""
    word = ""
    for n, part in enumerate(re.split(r"\$\{\{\s*(.*?)\s*\}\}", str(text))):
        if n % 2 == 0:
            word += shlex.quote(part) if part else ""
        elif part in values:
            word += f'"{values[part]}"'
        else:
            stop(f"unknown expression: {part}")
    return word or "''"


def env(names, values):
    return "".join(f"export {name}={value(text, values)}\n" for name, text in (names or {}).items())


def parts(name, job):
    """The expressions of each part of a job with a matrix. Another job has one part."""
    if "strategy" not in job:
        return [VALUES]
    matrix = job["strategy"].get("matrix")
    if set(job["strategy"]) - {"fail-fast", "matrix"} or not isinstance(matrix, dict) or len(matrix) != 1:
        stop(f"the job {name} has an unknown strategy")
    ((key, items),) = matrix.items()
    if key in ("include", "exclude") or not isinstance(items, list) or not items:
        stop(f"the job {name} has an unknown matrix")
    # GitHub compares numbers by value and this file compares text, so a number must have only one form.
    if not all(type(i) is int and i >= 0 or type(i) is str and re.fullmatch(r"[A-Za-z][\w.,-]*", i) for i in items):
        stop(f"the matrix of {name} has an unknown value")
    return [VALUES | {f"matrix.{key}": str(item), "strategy.job-total": str(len(items))} for item in items]


def condition(when, values):
    """None: the step does not run in this part. Else a bash condition."""
    if when is None:
        return '[ "$failed" = 0 ]'
    match = re.fullmatch(r"\$\{\{ !cancelled\(\)(?: && (matrix\.[\w-]+) == (0|[1-9]\d*))? \}\}", str(when))
    if not match or match[1] and match[1] not in values:
        stop(f"unknown condition: {when}")
    return "true" if not match[1] or values[match[1]] == match[2] else None


def steps(name, job, values):
    out = ""
    for n, step in enumerate(job["steps"]):
        unknown = set(step) - {"name", "uses", "with", "if", "run", "env", "working-directory", "timeout-minutes"}
        if unknown:
            stop(f"a step of {name} has {', '.join(sorted(unknown))}")
        if "uses" in step:
            if step["uses"].split("@")[0] not in ACTIONS:
                stop(f"unknown action: {step['uses']}")
            continue
        if "${{" in step["run"]:
            stop(f"a command of {name} has an expression")
        when = condition(step.get("if"), values)
        if when is None:
            continue
        title = shlex.quote(step.get("name") or step["run"].split("\n")[0])
        end = f"END_OF_STEP_{n}"
        out += f"""
cat >"$RUNNER_TEMP/step-{n}.sh" <<'{end}' || exit 1
{step['run'].rstrip()}
{end}
: >"$RUNNER_TEMP/path" || exit 1
if {when}; then
  echo "== "{title}
  (
    {env(step.get('env'), values).strip() or ':'}
    export GITHUB_PATH="$RUNNER_TEMP/path"
    cd {shlex.quote(step.get('working-directory', '.'))} && exec bash --noprofile --norc -eo pipefail "$RUNNER_TEMP/step-{n}.sh" </dev/null
  ) || {{ echo "FAILED: "{title}; failed=1; }}
  while IFS= read -r folder; do PATH=$folder:$PATH; done <"$RUNNER_TEMP/path"
fi
"""
    return out or stop(f"a part of {name} has no steps")


def script(ci, name):
    job = ci["jobs"].get(name) or stop(f"no job {name}")
    if name == "changes":
        # The step with an ID looks at earlier runs, and the action keeps its result for them. The others are checks.
        job = {"steps": [step for step in job["steps"] if "run" in step and "id" not in step]}
        if not job["steps"]:
            stop("the job changes has no checks")
    unknown = set(job) - {"needs", "if", "runs-on", "timeout-minutes", "env", "steps", "strategy"}
    if unknown:
        stop(f"the job {name} has {', '.join(sorted(unknown))}")
    if ci["defaults"] != {"run": {"shell": "bash"}}:
        stop("the steps have another shell")
    out = "set -u\nbad=0\n"
    every = parts(name, job)
    for n, values in enumerate(every, 1):
        # GitHub runs each part on a machine of its own. Here, one comes after the other, with clean files.
        fresh = f"""echo "== part {n} of {len(every)}"
[ "$PWD" = "${{RUNNER_TEMP%/*}}/source" ] && [ -e ../made-by-preflight ] || {{ echo "this deletes files, so it runs only in the checkout of preflight.sh"; exit 1; }}
git clean -ffdxq && git checkout -q -f HEAD || exit 1
RUNNER_TEMP=$RUNNER_TEMP/part-{n}
mkdir "$RUNNER_TEMP" "$RUNNER_TEMP/home" || exit 1
export HOME="$RUNNER_TEMP/home" GOPATH="$RUNNER_TEMP/gopath"
""" if len(every) > 1 else ""
        out += f"""(
{fresh}failed=0
{env(ci.get("env"), values)}{env(job.get("env"), values)}{steps(name, job, values)}
exit "$failed"
) || bad=1
"""
    return out + f'\n[ "$bad" = 0 ] || exit 1\necho "ci-job.py: each step of {name} passed"\n'


if __name__ == "__main__":
    if len(sys.argv) != 2:
        stop("usage: ci-job.py <job>")
    workflow = Path(__file__).resolve().parents[1] / "workflows/ci.yml"
    print(script(yaml.safe_load(workflow.read_text()), sys.argv[1]), end="")
