#!/usr/bin/env bash
#
# test-check-release-commits.sh — prove check-release-commits.sh
# reads what a release publishes besides the tree.
#
# Builds a throwaway repository and a stand-in private identifier
# list, and asserts that the check passes commits and a tag made
# with the release identity, and refuses, for the stated reason:
# another author, another committer, another tagger, a private
# identifier in a message, in a sign-off line, in a name, in a tag
# message, and a list that cannot be read. The matching text must
# never be printed.
#
# That promote.sh runs the check on what it is about to push is
# proved by test-promote.sh.
#
# Each stand-in sample is put together here, at run time, so that no
# file of this repository carries a string a stand-in class matches.
#
# Exits 0 when every assertion holds.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CHECK="${REPO_ROOT}/scripts/release/check-release-commits.sh"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/release-commits.XXXXXX")"
# shellcheck disable=SC2317,SC2329  # invoked via the EXIT trap
cleanup() { rm -rf "${WORK}"; }
trap cleanup EXIT

OUT="${WORK}/out.txt"
OK=0
FAIL=0
ok()   { OK=$((OK + 1)); echo "ok: $1"; }
fail() { FAIL=$((FAIL + 1)); echo "FAIL: $1" >&2; cat "${OUT}" >&2; }

NAME="Release Identity"
EMAIL="release@example.invalid"
SAMPLE="zz-standin-$((3 + 4))"
LIST="${WORK}/list.tsv"
printf '%s\t%s\t%s\n' "Stand-in class" 'zz-standin-[0-9]+' "${SAMPLE}" > "${LIST}"
export EVO_PRIVATE_IDENTIFIER_LIST="${LIST}"

# No ambient identity may help or hinder: every commit names its own.
unset GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

R="${WORK}/repo"
git init -q -b main "${R}"

# commit AUTHOR_NAME AUTHOR_EMAIL COMMITTER_NAME COMMITTER_EMAIL MESSAGE
commit() {
    GIT_AUTHOR_NAME="$1" GIT_AUTHOR_EMAIL="$2" \
        GIT_COMMITTER_NAME="$3" GIT_COMMITTER_EMAIL="$4" \
        git -C "${R}" commit -q --allow-empty -m "$5"
}
# tag NAME EMAIL TAG MESSAGE
tag() {
    GIT_COMMITTER_NAME="$1" GIT_COMMITTER_EMAIL="$2" \
        git -C "${R}" tag -a "$3" -m "$4"
}
good() { commit "${NAME}" "${EMAIL}" "${NAME}" "${EMAIL}" "$1"; }

run_check() {
    bash "${CHECK}" --repo "${R}" --name "${NAME}" --email "${EMAIL}" "$@" >"${OUT}" 2>&1
}
# expect_pass WHAT ARGS...
expect_pass() {
    local what="$1"; shift
    if run_check "$@"; then ok "${what}"; else fail "${what}: expected a pass"; fi
}
# expect_refusal WHAT REASON ARGS...
expect_refusal() {
    local what="$1" reason="$2"; shift 2
    if run_check "$@"; then
        fail "${what}: expected a refusal, got a pass"
    elif ! grep -Fq -- "${reason}" "${OUT}"; then
        fail "${what}: refused, but not for that reason (${reason})"
    elif grep -Fq -- "${SAMPLE}" "${OUT}"; then
        fail "${what}: the matching text was printed"
    else
        ok "${what}"
    fi
}

good "base"
BASE="$(git -C "${R}" rev-parse HEAD)"

# --- the clean case -------------------------------------------------
good "release v9.9.9.9"
tag "${NAME}" "${EMAIL}" v9.9.9.9 "release v9.9.9.9"
expect_pass "commit and annotated tag with the release identity" \
    --range "${BASE}..HEAD" --tag v9.9.9.9
if grep -Fq "1 commits in" "${OUT}" && grep -Fq "annotated tag read" "${OUT}"; then
    ok "the verdict says what was read"
else
    fail "the verdict does not say what was read"
fi
git -C "${R}" tag v9.9.9.8
expect_pass "a lightweight tag" --range "${BASE}..HEAD" --tag v9.9.9.8
expect_pass "an empty range, tag still read" --range "HEAD..HEAD" --tag v9.9.9.9
if grep -Fq "0 commits in" "${OUT}"; then
    ok "an empty range is reported as empty"
else
    fail "an empty range is not reported as empty"
fi

# --- identity -------------------------------------------------------
CLEAN="$(git -C "${R}" rev-parse HEAD)"
commit "Someone Else" "${EMAIL}" "${NAME}" "${EMAIL}" "another author name"
expect_refusal "another author name" "the author is not the release identity" --range "${CLEAN}..HEAD"
git -C "${R}" reset -q --hard "${CLEAN}"
commit "${NAME}" "other@example.invalid" "${NAME}" "${EMAIL}" "another author address"
expect_refusal "another author address" "the author is not the release identity" --range "${CLEAN}..HEAD"
git -C "${R}" reset -q --hard "${CLEAN}"
commit "${NAME}" "${EMAIL}" "Someone Else" "other@example.invalid" "another committer"
expect_refusal "another committer" "the committer is not the release identity" --range "${CLEAN}..HEAD"
git -C "${R}" reset -q --hard "${CLEAN}"

# A bad commit below the tip is found too.
commit "Someone Else" "other@example.invalid" "${NAME}" "${EMAIL}" "below the tip"
good "tip"
expect_refusal "another author below the tip of the range" \
    "the author is not the release identity" --range "${CLEAN}..HEAD"
git -C "${R}" reset -q --hard "${CLEAN}"

tag "Someone Else" "other@example.invalid" v9.9.9.7 "release"
expect_refusal "another tagger" "the tagger is not the release identity" \
    --range "${BASE}..HEAD" --tag v9.9.9.7
expect_refusal "a tag that does not exist" "does not exist" \
    --range "${BASE}..HEAD" --tag v0.0.0.1

# --- private identifiers --------------------------------------------
good "mentions ${SAMPLE} in the subject"
expect_refusal "a private identifier in a subject" \
    "the message carries a private identifier (Stand-in class)" --range "${CLEAN}..HEAD"
git -C "${R}" reset -q --hard "${CLEAN}"
good "release

Signed-off-by: ${SAMPLE} <${EMAIL}>"
expect_refusal "a private identifier in a sign-off line" \
    "the message carries a private identifier (Stand-in class)" --range "${CLEAN}..HEAD"
git -C "${R}" reset -q --hard "${CLEAN}"
commit "${SAMPLE}" "${EMAIL}" "${NAME}" "${EMAIL}" "private author name"
expect_refusal "a private identifier as the author's name" \
    "the author or committer carries a private identifier (Stand-in class)" --range "${CLEAN}..HEAD"
git -C "${R}" reset -q --hard "${CLEAN}"
commit "${NAME}" "${EMAIL}" "${NAME}" "${SAMPLE}@example.invalid" "private committer address"
expect_refusal "a private identifier in the committer's address" \
    "the author or committer carries a private identifier (Stand-in class)" --range "${CLEAN}..HEAD"
git -C "${R}" reset -q --hard "${CLEAN}"
tag "${NAME}" "${EMAIL}" v9.9.9.6 "cut on ${SAMPLE}"
expect_refusal "a private identifier in a tag message" \
    "tag v9.9.9.6: the message carries a private identifier (Stand-in class)" \
    --range "${BASE}..HEAD" --tag v9.9.9.6
tag "${SAMPLE}" "${EMAIL}" v9.9.9.5 "release"
expect_refusal "a private identifier as the tagger's name" \
    "tag v9.9.9.5: the tagger carries a private identifier (Stand-in class)" \
    --range "${BASE}..HEAD" --tag v9.9.9.5

# --- the list -------------------------------------------------------
if env -u EVO_PRIVATE_IDENTIFIER_LIST bash "${CHECK}" --repo "${R}" --name "${NAME}" \
    --email "${EMAIL}" --range "${BASE}..HEAD" >"${OUT}" 2>&1; then
    fail "no list named: expected a refusal, got a pass"
elif grep -Fq "the private identifier list could not be read" "${OUT}"; then
    ok "no list named: refused"
else
    fail "no list named: refused, but not for that reason"
fi
rc=0
bash "${CHECK}" --repo "${R}" --range "${BASE}..HEAD" >"${OUT}" 2>&1 || rc=$?
if [[ ${rc} -eq 2 ]]; then ok "no identity given: usage error"; else fail "no identity given: expected exit 2, got ${rc}"; fi
rc=0
bash "${CHECK}" --repo "${R}" --name "${NAME}" --email "${EMAIL}" --range "no-such-ref..HEAD" >"${OUT}" 2>&1 || rc=$?
if [[ ${rc} -eq 1 ]] && grep -Fq "names no commit" "${OUT}"; then
    ok "a range end that names no commit: refused"
else
    fail "a range end that names no commit: expected a refusal, got exit ${rc}"
fi

echo "release-commit check fixture: ${OK} ok, ${FAIL} fail"
[[ ${FAIL} -eq 0 ]]
