#!/usr/bin/env bash
#
# check-public-leaks.sh — guard against text that must not be
# published from this repository.
#
# Two kinds of text are looked for.
#
# Working-voice identifiers: references that only mean something
# inside the project's engineering process, such as decision-record,
# risk and parked-decision numbers, buildout phase names, internal
# document names, engineering roles and the names of engineering
# repositories. A reader of the published schemas cannot
# follow them; the text should state the constraint itself. They are
# looked for in the schema, tool, script and workflow files and in the
# top-level documents.
#
# Private identifiers: the addresses, host names, accounts and network
# names of the infrastructure a release is validated on, and
# maintainer names and contact details. None of them is written here:
# a guard that spells them out publishes them. They are read from the
# private identifier list (see private-identifiers.sh) and looked for
# in every file of the tree, the guard scripts included, and in the
# path names. A release step that cannot read the list fails.
#
# Usage:
#   check-public-leaks.sh [--public-classes-only]
#
# --public-classes-only skips the private classes and says so in the
# verdict. It is for a checkout that cannot hold the private list,
# such as a contributor's clone. No release step passes it.
#
# Exits 0 when clean. Exits 1 with a punch list when any pattern
# matches, when the private identifier list cannot be read, or when
# the tree holds no file to read. Exits 2 on a usage error.

set -eo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${REPO_ROOT}"

# The name the private identifier list knows this repository by.
GATE_REPO="evo-catalogue-schemas"

# shellcheck source=scripts/preflight/private-identifiers.sh
source "${REPO_ROOT}/scripts/preflight/private-identifiers.sh"

PUBLIC_ONLY=0
case "${1:-}" in
    "") ;;
    --public-classes-only) PUBLIC_ONLY=1 ;;
    *)
        echo "usage: check-public-leaks.sh [--public-classes-only]" >&2
        exit 2
        ;;
esac

# The private classes are read before anything is scanned: a release
# step that cannot read them has no business reporting on the rest.
PRIVATE_LABELS=()
PRIVATE_PATTERNS=()
if [[ ${PUBLIC_ONLY} -eq 0 ]]; then
    if ! load_private_identifiers "${GATE_REPO}"; then
        echo "public-leak check: FAILED, the private identifier list could not be read." >&2
        echo "Every release step reads it. --public-classes-only is for a checkout" >&2
        echo "that cannot hold the list, and proves the working-voice classes only." >&2
        exit 1
    fi
fi

SCAN_PATHS=(
    "schemas"
    "tools"
    "scripts"
    ".github"
)
TOP_LEVEL_DOCS=(
    "README.md"
    "CHANGELOG.md"
    "CONTRIBUTING.md"
    "NOTICE"
    "TRADEMARK.md"
)

declare -a FAILURES=()

scan_pattern() {
    local label="$1"
    local pattern="$2"
    # The guard and its self-test are named by exact path and left out:
    # the guard spells out the patterns it looks for, and the self-test
    # carries the samples it plants. Everything else under the scanned
    # paths is read, a new file beside them included.
    local hits
    hits="$(grep -rnIE -- "${pattern}" "${SCAN_PATHS[@]}" "${TOP_LEVEL_DOCS[@]}" 2>/dev/null | \
            grep -vE "^scripts/preflight/check-public-leaks(-positive)?\.sh:" || true)"
    if [[ -n "${hits}" ]]; then
        FAILURES+=("=== ${label} ===")
        FAILURES+=("${hits}")
        FAILURES+=("")
    fi
}

scan_pattern "Decision-record identifiers" '\bADR-[0-9]{3,}\b'
scan_pattern "Risk-register identifiers (R-NNN)" '\bR-[0-9]{3,}\b'
scan_pattern "Parked-decision identifiers (PD-NNN)" '\bPD-[0-9]+\b'
scan_pattern "Engineering document names" \
    '\b(SESSION_LOG|RISKS|PARKED_DECISIONS|V0\.[0-9]+\.[0-9]+_SCOPE|VENDOR_EXTENSION_OPTIONS|GAPS)\b'
scan_pattern "Release-preparation narrative" 'closure-debt|closure debt'
scan_pattern "Buildout phase identifiers" 'Phase [0-9]+\.[A-Za-z0-9]+|Phase [A-Z]\.[0-9]+'
scan_pattern "Engineering-side roles" 'Engineering Authority'
scan_pattern "Engineering repository names" '\b(evo-internal|evo-[a-z-]+-eng)\b'

# Private identifiers: every file of the tree. In a git checkout that
# is every committed path; in a plain directory, such as the staging
# tree a release is published from, every file found there. Which of
# the two this is is decided by whether this directory is the top of a
# git checkout, never by whether a listing came back empty: an empty
# listing is a failure, not a pass.
ALL_FILES=()
if [[ ${PUBLIC_ONLY} -eq 0 ]]; then
    top="$(git rev-parse --show-toplevel 2>/dev/null || true)"
    if [[ -n "${top}" && "$(cd "${top}" && pwd -P)" == "$(pwd -P)" ]]; then
        SUBJECT="committed paths"
        mapfile -d '' -t ALL_FILES < <(git ls-files -z)
    else
        SUBJECT="files"
        mapfile -d '' -t ALL_FILES < <(find . -name .git -prune -o -type f -print0 \
            | sed -z 's#^\./##' | sort -z)
    fi
    if [[ ${#ALL_FILES[@]} -eq 0 ]]; then
        echo "public-leak check: FAILED, no file to scan (${SUBJECT})." >&2
        echo "A check that read nothing has shown nothing." >&2
        exit 1
    fi
fi

scan_private() {
    local label="$1" pattern="$2" hits names
    hits=$(printf '%s\0' "${ALL_FILES[@]}" \
        | xargs -0 grep -HnIE -- "${pattern}" 2>/dev/null || true)
    # The path names themselves: a published tree publishes them too.
    names=$(printf '%s\n' "${ALL_FILES[@]}" | grep -E -- "${pattern}" || true)
    if [[ -n "${names}" ]]; then
        names=$(printf '%s\n' "${names}" | sed 's/^/(path name) /')
        hits="${hits:+${hits}
}${names}"
    fi
    if [[ -n "${hits}" ]]; then
        FAILURES+=("=== ${label} ===")
        FAILURES+=("${hits}")
        FAILURES+=("")
    fi
}

for i in "${!PRIVATE_PATTERNS[@]}"; do
    scan_private "${PRIVATE_LABELS[$i]}" "${PRIVATE_PATTERNS[$i]}"
done

if [[ ${#FAILURES[@]} -gt 0 ]]; then
    printf '%s\n' "${FAILURES[@]}"
    echo
    echo "FAIL: text that must not be published was found. Rewrite each"
    echo "      line to state the constraint directly, then run this"
    echo "      check again."
    exit 1
fi

if [[ ${PUBLIC_ONLY} -eq 1 ]]; then
    echo "OK: public-leak scan clean across ${SCAN_PATHS[*]} and the top-level documents (private identifier list not read: working-voice classes only)"
else
    echo "OK: public-leak scan clean across ${SCAN_PATHS[*]} and the top-level documents; ${#PRIVATE_PATTERNS[@]} private identifier classes read over ${#ALL_FILES[@]} ${SUBJECT}"
fi
exit 0
