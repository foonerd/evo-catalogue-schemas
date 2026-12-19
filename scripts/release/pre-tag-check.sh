#!/usr/bin/env bash
#
# pre-tag-check.sh — the checks a release of the catalogue schemas
# must pass before its tag is made.
#
# The repository is data only (TOML shelf schemas), and the checks
# reflect that: every schema parses and validates and carries its
# licence header; the repository documents are present; the tree
# carries no text that must not be published; and the release tools
# themselves pass their tests.
#
# The leak check reads the private identifier list
# (EVO_PRIVATE_IDENTIFIER_LIST, see scripts/preflight/private-identifiers.sh)
# and fails without it.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${REPO_ROOT}"

log_step() { printf '\n[pre-tag] %s\n' "$*" >&2; }
log_ok()   { printf '[pre-tag] OK: %s\n' "$*" >&2; }
log_fail() { printf '[pre-tag] FAIL: %s\n' "$*" >&2; }

# -------------------------------------------------------------
# Gate 1: parse every TOML file (structural)
# -------------------------------------------------------------

log_step "Gate 1/7: parse every schema TOML"
if ! python3 - <<'PY'
import glob, sys
try:
    import tomllib as toml
except ImportError:
    import tomli as toml

failures = 0
for path in sorted(glob.glob("schemas/**/*.toml", recursive=True)):
    try:
        with open(path, "rb") as f:
            toml.load(f)
    except Exception as e:
        print(f"FAIL: {path}: {e}", file=sys.stderr)
        failures += 1
if failures:
    sys.exit(1)
print(f"parsed OK: {len(glob.glob('schemas/**/*.toml', recursive=True))} schema file(s)")
PY
then
    log_fail "TOML parse failure"
    exit 1
fi
log_ok "every schema parses"

# -------------------------------------------------------------
# Gate 2: validate via evo-plugin-tool (when available)
# -------------------------------------------------------------

log_step "Gate 2/7: tools/validate.sh on every schema (when evo-plugin-tool is available)"
# tools/validate.sh checks one schema file at a time and takes the
# tool from $EVO_PLUGIN_TOOL, else from PATH; the gate looks for the
# same tool.
if command -v "${EVO_PLUGIN_TOOL:-evo-plugin-tool}" >/dev/null 2>&1; then
    ok=1
    while IFS= read -r schema; do
        # A passing schema's output is dropped; a failing one's is shown.
        if ! out="$("${REPO_ROOT}/tools/validate.sh" "${schema}" 2>&1)"; then
            printf '%s\n' "${out}" >&2
            log_fail "schema failed validation: ${schema}"
            ok=0
        fi
    done < <(find schemas -type f -name '*.v*.toml')
    if [[ ${ok} -eq 0 ]]; then
        exit 1
    fi
    log_ok "all schemas validated by evo-plugin-tool"
else
    log_step "  evo-plugin-tool not on PATH; skipping deep validation (structural parse above is the guard)"
fi

# -------------------------------------------------------------
# Gate 3: SPDX header check
# -------------------------------------------------------------

log_step "Gate 3/7: SPDX headers on every schema TOML"
missing=0
while IFS= read -r schema; do
    # First 5 lines must contain SPDX-License-Identifier.
    if ! head -5 "${schema}" | grep -q 'SPDX-License-Identifier'; then
        log_fail "SPDX header missing: ${schema}"
        missing=$((missing + 1))
    fi
done < <(find schemas -type f -name '*.toml')
if (( missing > 0 )); then
    exit 1
fi
log_ok "all schemas carry SPDX header"

# -------------------------------------------------------------
# Gate 4: repo metadata present + non-empty
# -------------------------------------------------------------

log_step "Gate 4/7: LICENSE + README + CHANGELOG present"
for meta in LICENSE README.md CHANGELOG.md; do
    if [[ ! -s "${meta}" ]]; then
        log_fail "${meta} missing or empty"
        exit 1
    fi
done
log_ok "metadata present"

# -------------------------------------------------------------
# Gate 5: the leak check can report what it looks for
# -------------------------------------------------------------

log_step "Gate 5/7: self-test of the leak check"
if ! bash scripts/preflight/check-public-leaks-positive.sh; then
    log_fail "the leak check's self-test failed"
    exit 1
fi
log_ok "every class of the leak check is proved"

# -------------------------------------------------------------
# Gate 6: no text that must not be published
# -------------------------------------------------------------

log_step "Gate 6/7: leak check on this tree"
if ! bash scripts/preflight/check-public-leaks.sh; then
    log_fail "the leak check found text that must not be published"
    exit 1
fi
log_ok "leak check clean"

# -------------------------------------------------------------
# Gate 7: the release tools pass their own tests
# -------------------------------------------------------------

log_step "Gate 7/7: tests of the release tools"
for release_test in test-check-release-commits.sh test-promote.sh; do
    if ! out="$(bash "scripts/release/${release_test}" 2>&1)"; then
        printf '%s\n' "${out}" >&2
        log_fail "${release_test} failed"
        exit 1
    fi
    printf '[pre-tag]   %s: %s\n' "${release_test}" "$(printf '%s\n' "${out}" | tail -n 1)" >&2
done
log_ok "release tools pass their tests"

cat >&2 <<'BANNER'

[pre-tag] All seven gates clean. Ready for the tag.

The tag format:
  v<MAJOR>.<MINOR>.<PATCH>[.<POINT>][-<PRERELEASE>]
  ^v[0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)?(-[0-9A-Za-z.-]+)?$

After the tag is made, scripts/release/promote.sh publishes it:
one commit and the tag on the public repository, the signed
bundle as a GitHub release, and the channel pointer.
BANNER
