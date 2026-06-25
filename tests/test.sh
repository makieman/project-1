#!/bin/bash
set -uo pipefail

TEST_LOG=$(mktemp /tmp/sequoia-verifier.XXXXXX.log)
export TEST_LOG

cleanup_and_reward() {
    local exit_code=$?
    mkdir -p /logs/verifier
    if [ "${exit_code}" -eq 0 ]; then
        echo 1 > /logs/verifier/reward.txt
    else
        echo 0 > /logs/verifier/reward.txt
    fi
    if [ ! -f /logs/verifier/reward.json ]; then
        # harbor's VerifierResult requires reward.json to be a flat mapping of
        # name -> number and reads rewards["reward"] as the scalar score. Keep
        # every value numeric; diagnostics go to a sibling text file so they
        # never violate that schema.
        python3 - "${exit_code}" "$TEST_LOG" "$STDOUT_LOG" "$STDERR_LOG" <<'PY' 2>/dev/null || \
            echo '{"reward":0.0,"resolved":0}' > /logs/verifier/reward.json
import json, sys
rc = int(sys.argv[1])
tail = ""
for path in sys.argv[2:]:
    try:
        with open(path, "r", errors="replace") as f:
            tail += f"\n--- {path} ---\n" + f.read()[-3000:]
    except Exception:
        pass
with open("/logs/verifier/reward.json", "w") as f:
    json.dump({"reward": 0.0 if rc != 0 else 1.0,
               "resolved": 0 if rc != 0 else 1}, f)
with open("/logs/verifier/diagnostic.log", "w") as f:
    f.write(f"verifier exit rc={rc} (no reward.json from scoring step)\n")
    f.write(tail)
PY
    fi
    rm -f "$STDOUT_LOG" "$STDERR_LOG" "$TEST_LOG" 2>/dev/null || true
    exit "${exit_code}"
}

STDOUT_LOG=$(mktemp)
STDERR_LOG=$(mktemp)
export STDOUT_LOG STDERR_LOG
trap cleanup_and_reward EXIT

cd "/repo" 2>/dev/null || cd /app 2>/dev/null || cd /testbed 2>/dev/null || cd /repo 2>/dev/null || cd /workspace 2>/dev/null || { echo "ERROR: No repo workdir found (/repo/app/testbed/repo/workspace)"; exit 1; }
REPO_WORKDIR=$(pwd)

if [ -d /var/lib/apt/.a8f1c ] && [ ! -d "$REPO_WORKDIR/.git/refs/heads" ]; then
    rm -rf "$REPO_WORKDIR/.git"
    mv /var/lib/apt/.a8f1c "$REPO_WORKDIR/.git"
fi

GOLD_CHECKOUT=$(python3 -c "
import json
with open('/tests/config.json') as f:
    config = json.load(f)
cmd = (config.get('before_repo_set_cmd') or '').strip()
if cmd:
    print(cmd.split('\n')[-1])
" 2>/dev/null || echo "")

if [ -n "$GOLD_CHECKOUT" ]; then
    echo "Running gold tests checkout: $GOLD_CHECKOUT"
    bash -c "$GOLD_CHECKOUT" || { echo "ERROR: Gold tests checkout failed"; exit 1; }
fi

if [ -f /tests/test_patch.diff ]; then
    echo "Applying test_patch.diff"
    git apply --whitespace=nowarn /tests/test_patch.diff 2>/dev/null \
        || patch -p1 -i /tests/test_patch.diff \
        || echo "WARNING: test_patch.diff failed to apply" >&2
fi

TEST_FILES=$(python3 -c "
import json
with open('/tests/config.json') as f:
    config = json.load(f)
    test_files_raw = config.get('selected_test_files_to_run', [])
    if isinstance(test_files_raw, str):
        test_files = json.loads(test_files_raw)
    elif isinstance(test_files_raw, list):
        test_files = test_files_raw
    else:
        test_files = []
    if test_files:
        print(','.join(test_files))
" 2>/dev/null || echo "")

# Config-driven test command(s), upstream SWE-rebench model: the task declares
# exactly what to run via config.json "test_cmd" (string or list). This is
# language-agnostic -- there is no per-language dispatch and no "supported
# languages" list to fall off. Empty for legacy tasks, which fall back to the
# historical pytest default below.
TEST_CMD=$(python3 -c "
import json
with open('/tests/config.json') as f:
    cmds = json.load(f).get('test_cmd') or []
if isinstance(cmds, str):
    cmds = [cmds]
print('\n'.join(c for c in cmds if isinstance(c, str) and c.strip()))
" 2>/dev/null || echo "")

run_test_inline() {
    # Never abort on a non-zero test exit -- failing tests are normal and the
    # score comes from the parsed results, not this command's exit code.
    set +e
    WORKDIR_HINT="/repo"
    cd "$WORKDIR_HINT" 2>/dev/null || cd /app 2>/dev/null || cd /testbed 2>/dev/null || cd /repo 2>/dev/null || cd /workspace

    if [ -n "$TEST_CMD" ]; then
        echo "Running configured test_cmd (language-agnostic)..."
        # Frameworks that write machine-readable reports off-stdout (maven /
        # gradle JUnit XML, etc.) should have the task's test_cmd cat those
        # reports to stdout so the configured log_parser can read them.
        bash -c "$TEST_CMD" 2>&1
    else
        echo "Running pytest (default; no test_cmd configured)..."
        export PYTHONPATH="$WORKDIR_HINT:${PYTHONPATH:-}"
        export PATH="$WORKDIR_HINT/bin:${PATH:-/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin}"
        if [ -n "$TEST_FILES" ]; then
            IFS=',' read -r -a _files <<< "$TEST_FILES"
            pytest "${_files[@]}" -v --tb=short
        else
            pytest -v --tb=short
        fi
    fi
    return 0
}

set +e
run_test_inline \
    > >(tee -a "$STDOUT_LOG" "$TEST_LOG" >/dev/null) \
    2> >(tee -a "$STDERR_LOG" "$TEST_LOG" >&2)
RUN_EXIT_CODE=$?
set -e

python3 /tests/log_parsers.py "$STDOUT_LOG" "$STDERR_LOG" /tmp/output.json /tests/config.json

if [ ! -f /tmp/output.json ]; then
    echo "ERROR: Parser did not generate output.json"
    echo "=== STDOUT ==="
    cat "$STDOUT_LOG"
    echo "=== STDERR ==="
    cat "$STDERR_LOG"
    exit 1
fi

cp /tmp/output.json /logs/verifier/output.json 2>/dev/null || true
cp "$STDOUT_LOG" /logs/verifier/run-script-stdout.txt 2>/dev/null || true
cp "$STDERR_LOG" /logs/verifier/run-script-stderr.txt 2>/dev/null || true
cp -f "$STDOUT_LOG" /logs/verifier/test-cmd-stdout.txt 2>/dev/null || true
cp -f "$STDERR_LOG" /logs/verifier/test-cmd-stderr.txt 2>/dev/null || true

python3 - <<'PY_SCORE'
import json
import sys


def _coerce(value):
    if isinstance(value, list):
        return value
    if isinstance(value, str):
        try:
            return json.loads(value)
        except json.JSONDecodeError:
            return []
    return []


def _matches(target, candidates):
    """Suffix-tolerant match.

    Count `target` as matched if it is exactly equal to any candidate, OR if
    any candidate ends with '/' + target, OR target ends with '/' + candidate.
    Handles path-prefix mismatches such as pytest emitting
    'tests/foo.py::test_x' while FAIL_TO_PASS lists 'foo.py::test_x'.
    """
    if target in candidates:
        return True
    for c in candidates:
        if c.endswith('/' + target) or target.endswith('/' + c):
            return True
    return False


with open('/tmp/output.json', 'r') as f:
    results = json.load(f)
with open('/tests/config.json', 'r') as f:
    config = json.load(f)

fail_to_pass = list(_coerce(config.get('fail_to_pass') or config.get('FAIL_TO_PASS') or []))
pass_to_pass = list(_coerce(config.get('pass_to_pass') or config.get('PASS_TO_PASS') or []))
passed_tests = {t.get('name', '') for t in results.get('tests', []) if t.get('status') == 'PASSED'}

fail_to_pass_passed = sum(1 for f in fail_to_pass if _matches(f, passed_tests))
fail_to_pass_missing = [f for f in fail_to_pass if not _matches(f, passed_tests)]
pass_to_pass_passed = sum(1 for p in pass_to_pass if _matches(p, passed_tests))
pass_to_pass_missing = [p for p in pass_to_pass if not _matches(p, passed_tests)]

success = (fail_to_pass_passed == len(fail_to_pass)) and (pass_to_pass_passed == len(pass_to_pass))
total_required = len(fail_to_pass) + len(pass_to_pass)
total_required_passed = fail_to_pass_passed + pass_to_pass_passed

print(f"Required tests: {total_required}")
print(f"Passed tests: {len(passed_tests)}")
print(f"Required tests that passed: {total_required_passed}")

# harbor's VerifierResult requires reward.json to be a flat mapping of
# name -> number, and reads rewards["reward"] as the scalar score. Keep every
# value numeric; richer diagnostics are surfaced via stdout / the missing lists.
reward_payload = {
    "reward": 1.0 if success else 0.0,
    "resolved": 1 if success else 0,
    "fail_to_pass_total": len(fail_to_pass),
    "fail_to_pass_passed": fail_to_pass_passed,
    "pass_to_pass_total": len(pass_to_pass),
    "pass_to_pass_passed": pass_to_pass_passed,
}
if fail_to_pass_missing:
    print("Missing fail_to_pass:", ", ".join(sorted(fail_to_pass_missing)))
if pass_to_pass_missing:
    print("Missing pass_to_pass:", ", ".join(sorted(pass_to_pass_missing)))
with open('/logs/verifier/reward.json', 'w') as f:
    json.dump(reward_payload, f, indent=2)

print("RESULT:", "PASSED" if success else "FAILED")
sys.exit(0 if success else 1)
PY_SCORE

EVAL_EXIT_CODE=$?
exit "${EVAL_EXIT_CODE}"
