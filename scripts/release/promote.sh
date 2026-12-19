#!/usr/bin/env bash
#
# promote.sh — publish a release of the catalogue schemas.
#
# Takes the tree of a release tag in this working copy, checks it, and
# publishes it in two places:
#
#   - the public schemas repository: one commit on `main` on top of the
#     previous release tag, the release tag, and a GitHub release that
#     carries the signed schema bundle;
#   - the schemas release-plane repository: the channel pointer advanced
#     to the new schema-set version, signed.
#
# Steps:
#
#   1. Preconditions. Nothing is built before they hold.
#   2. The tag's tree is extracted into a staging directory. Paths
#      listed in `.scrub-exclude`, when the tree carries that file, are
#      removed from it, and so is the list.
#   3. The leak check and its self-test run on the staging tree, and
#      every schema file in it is parsed.
#   4. The staging tree becomes one commit on the public `main`, on top
#      of the previous release tag, and the release tag is made there.
#      The public repository's own workflow files are kept as they are;
#      workflow files in the staging tree are not copied.
#   5. The bundle is built from the public tag (`schemas/` only), hashed
#      and signed. The channel pointer is advanced, signed and committed.
#   6. Every commit made, and the tag, is read by
#      check-release-commits.sh: release identity, no private identifier.
#   7. Push: the public `main` and tag, the GitHub release with bundle
#      and signature, the release-plane `main`.
#
# Everything up to step 6 is local. Nothing is pushed unless all of it
# passed.
#
# Usage:
#
#   scripts/release/promote.sh \
#     --tag VERSION \
#     --public-repo PATH \
#     --artefacts-repo PATH \
#     --channel {dev|test|prod} \
#     --signing-key PATH \
#     [--prev-tag VERSION] \
#     [--allow-retag] \
#     [--dry-run] \
#     [--no-push]
#
#   --tag VERSION         The release tag. It must exist in this working
#                         copy and point at its HEAD.
#   --public-repo PATH    A clean checkout of the public schemas
#                         repository, on `main`.
#   --artefacts-repo PATH A clean checkout of the schemas release-plane
#                         repository, on `main`.
#   --channel NAME        The channel whose pointer is advanced.
#   --signing-key PATH    The ed25519 release key, PEM.
#   --prev-tag VERSION    The previous public release tag. Default: the
#                         latest tag of the public checkout other than
#                         the release tag itself.
#   --allow-retag         The public tag exists already and is to be
#                         replaced. Without it an existing tag refuses.
#   --dry-run             Run every step on throwaway copies of the two
#                         checkouts. Neither checkout is changed and
#                         nothing is pushed. Ends with what would be
#                         published.
#   --no-push             Change the two checkouts, push nothing.
#
# The private identifier list is required (EVO_PRIVATE_IDENTIFIER_LIST,
# see scripts/preflight/private-identifiers.sh).
#
# Exits 0 on success, 2 on a usage error, 3 when a precondition does not
# hold, 4 when a check refuses what was about to be published.

set -euo pipefail

TAG=""
PUBLIC_REPO=""
ARTEFACTS_REPO=""
CHANNEL=""
SIGNING_KEY=""
PREV_TAG=""
ALLOW_RETAG=0
DRY_RUN=0
NO_PUSH=0

# Every commit and tag this script makes carries the release
# identity, whatever the checkouts or the machine are set to.
RELEASE_COMMIT_NAME="Just a nerd"
RELEASE_COMMIT_EMAIL="157698061+foonerd@users.noreply.github.com"
export GIT_AUTHOR_NAME="${RELEASE_COMMIT_NAME}"
export GIT_AUTHOR_EMAIL="${RELEASE_COMMIT_EMAIL}"
export GIT_COMMITTER_NAME="${RELEASE_COMMIT_NAME}"
export GIT_COMMITTER_EMAIL="${RELEASE_COMMIT_EMAIL}"

print_usage() {
    sed -n '2,/^# Exits 0/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

need_value() {
    if [[ $# -lt 2 ]]; then
        echo "promote.sh: $1 needs a value" >&2
        exit 2
    fi
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --tag)            need_value "$@"; TAG="$2"; shift 2 ;;
        --public-repo)    need_value "$@"; PUBLIC_REPO="$2"; shift 2 ;;
        --artefacts-repo) need_value "$@"; ARTEFACTS_REPO="$2"; shift 2 ;;
        --channel)        need_value "$@"; CHANNEL="$2"; shift 2 ;;
        --signing-key)    need_value "$@"; SIGNING_KEY="$2"; shift 2 ;;
        --prev-tag)       need_value "$@"; PREV_TAG="$2"; shift 2 ;;
        --allow-retag)    ALLOW_RETAG=1; shift ;;
        --dry-run)        DRY_RUN=1; shift ;;
        --no-push)        NO_PUSH=1; shift ;;
        -h|--help)        print_usage; exit 0 ;;
        *)
            echo "promote.sh: unknown argument: $1" >&2
            echo "Run with --help for usage." >&2
            exit 2
            ;;
    esac
done

for required in "--tag:${TAG}" "--public-repo:${PUBLIC_REPO}" \
    "--artefacts-repo:${ARTEFACTS_REPO}" "--channel:${CHANNEL}" \
    "--signing-key:${SIGNING_KEY}"; do
    if [[ -z "${required#*:}" ]]; then
        echo "promote.sh: ${required%%:*} is required" >&2
        exit 2
    fi
done

case "${CHANNEL}" in
    dev|test|prod) ;;
    *)
        echo "promote.sh: --channel must be dev, test or prod: ${CHANNEL}" >&2
        exit 2
        ;;
esac

#   vMAJOR.MINOR.PATCH[.POINT][-PRERELEASE]
TAG_FORMAT_REGEX='^v[0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)?(-[0-9A-Za-z.-]+)?$'
if ! [[ "${TAG}" =~ ${TAG_FORMAT_REGEX} ]]; then
    echo "promote.sh: --tag is not a release tag (${TAG_FORMAT_REGEX}): ${TAG}" >&2
    exit 2
fi
if [[ -n "${PREV_TAG}" ]] && ! [[ "${PREV_TAG}" =~ ${TAG_FORMAT_REGEX} ]]; then
    echo "promote.sh: --prev-tag is not a release tag (${TAG_FORMAT_REGEX}): ${PREV_TAG}" >&2
    exit 2
fi

for dir in "${PUBLIC_REPO}" "${ARTEFACTS_REPO}"; do
    if [[ ! -d "${dir}" ]]; then
        echo "promote.sh: no such directory: ${dir}" >&2
        exit 2
    fi
done
PUBLIC_REPO="$(cd "${PUBLIC_REPO}" && pwd)"
ARTEFACTS_REPO="$(cd "${ARTEFACTS_REPO}" && pwd)"

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

log_step()  { printf '\n[promote.sh] %s\n' "$*" >&2; }
log_dry()   { printf '[promote.sh][dry-run] %s\n' "$*" >&2; }
log_error() { printf '[promote.sh][ERROR] %s\n' "$*" >&2; }
refuse()    { log_error "$*"; exit 3; }

# -------------------------------------------------------------
# Step 1: preconditions
# -------------------------------------------------------------

log_step "Step 1/7: preconditions"

# The checks read the private identifier list. Refuse now, before
# anything is built, when it cannot be read.
if [[ -z "${EVO_PRIVATE_IDENTIFIER_LIST:-}" || ! -r "${EVO_PRIVATE_IDENTIFIER_LIST}" ]]; then
    refuse "EVO_PRIVATE_IDENTIFIER_LIST must name the private identifier list; the checks cannot run without it"
fi
[[ -r "${SIGNING_KEY}" ]] || refuse "the signing key cannot be read"
command -v openssl >/dev/null 2>&1 || refuse "openssl is required to sign the bundle and the pointer"
command -v python3 >/dev/null 2>&1 || refuse "python3 is required"
if [[ ${DRY_RUN} -eq 0 && ${NO_PUSH} -eq 0 ]] && ! command -v gh >/dev/null 2>&1; then
    refuse "the gh CLI is required to create the GitHub release"
fi

# clean_checkout_on_main PATH WHAT
clean_checkout_on_main() {
    local path="$1" what="$2" branch
    if ! git -C "${path}" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        refuse "${what} is not a git checkout: ${path}"
    fi
    if [[ -n "$(git -C "${path}" status --porcelain)" ]]; then
        refuse "${what} has uncommitted changes: ${path}"
    fi
    branch="$(git -C "${path}" rev-parse --abbrev-ref HEAD)"
    if [[ "${branch}" != "main" ]]; then
        refuse "${what} is not on main (on ${branch}): ${path}"
    fi
}

if [[ -n "$(git -C "${REPO_ROOT}" status --porcelain)" ]]; then
    refuse "this working copy has uncommitted changes"
fi
if ! git -C "${REPO_ROOT}" rev-parse --verify --quiet "refs/tags/${TAG}" >/dev/null; then
    refuse "tag ${TAG} does not exist in this working copy"
fi
if [[ "$(git -C "${REPO_ROOT}" rev-parse HEAD)" != "$(git -C "${REPO_ROOT}" rev-parse "refs/tags/${TAG}^{commit}")" ]]; then
    refuse "tag ${TAG} does not point at HEAD of this working copy"
fi

clean_checkout_on_main "${PUBLIC_REPO}" "the public checkout"
clean_checkout_on_main "${ARTEFACTS_REPO}" "the release-plane checkout"
if [[ "$(cd "${PUBLIC_REPO}" && pwd -P)" == "$(cd "${REPO_ROOT}" && pwd -P)" ]]; then
    refuse "--public-repo is this working copy; it must be a checkout of the public repository"
fi

if [[ -z "${PREV_TAG}" ]]; then
    # The release's own tag, when it is being replaced, is not the
    # previous release.
    PREV_TAG="$(git -C "${PUBLIC_REPO}" describe --abbrev=0 --tags --exclude "${TAG}" "refs/tags/${TAG}^" 2>/dev/null \
        || git -C "${PUBLIC_REPO}" describe --abbrev=0 --tags --exclude "${TAG}" 2>/dev/null || true)"
    [[ -n "${PREV_TAG}" ]] || refuse "the public checkout has no earlier tag and --prev-tag was not given"
fi
if [[ "${PREV_TAG}" == "${TAG}" ]]; then
    refuse "the previous tag is the release tag itself: ${TAG}"
fi
if ! git -C "${PUBLIC_REPO}" rev-parse --verify --quiet "refs/tags/${PREV_TAG}" >/dev/null; then
    refuse "the previous tag ${PREV_TAG} does not exist in the public checkout"
fi
if [[ "$(printf '%s\n%s\n' "${TAG}" "${PREV_TAG}" | sort -V | tail -n 1)" == "${PREV_TAG}" ]]; then
    refuse "the previous tag ${PREV_TAG} sorts after ${TAG}"
fi

PUBLIC_TAG_EXISTS=0
if git -C "${PUBLIC_REPO}" rev-parse --verify --quiet "refs/tags/${TAG}" >/dev/null; then
    if [[ ${ALLOW_RETAG} -eq 0 ]]; then
        refuse "tag ${TAG} exists already in the public checkout; replacing it needs --allow-retag"
    fi
    PUBLIC_TAG_EXISTS=1
fi

POINTER_REL="channels/${CHANNEL}.toml"
[[ -f "${ARTEFACTS_REPO}/${POINTER_REL}" ]] \
    || refuse "the release-plane checkout has no ${POINTER_REL}"
for key in schema_set_version updated_at; do
    if [[ "$(grep -cE "^${key} = \"[^\"]*\"\$" "${ARTEFACTS_REPO}/${POINTER_REL}")" -ne 1 ]]; then
        refuse "${POINTER_REL} must carry exactly one ${key} line"
    fi
done

log_step "  tag ${TAG} on top of ${PREV_TAG}; channel ${CHANNEL}"
log_step "  public checkout:        ${PUBLIC_REPO}"
log_step "  release-plane checkout: ${ARTEFACTS_REPO}"
log_step "  dry-run: $([[ ${DRY_RUN} -eq 1 ]] && echo yes || echo no); push: $([[ ${DRY_RUN} -eq 1 || ${NO_PUSH} -eq 1 ]] && echo no || echo yes)"

WORK_DIR="$(mktemp -d -t evo-schemas-promote-XXXXXX)"
KEEP_DIR=""
# shellcheck disable=SC2317,SC2329  # invoked via the EXIT trap
cleanup() { rm -rf "${WORK_DIR}"; }
trap cleanup EXIT

# The public half of the signing key, to verify each signature made
# below. A key that openssl cannot read refuses here, before either
# checkout is changed.
VERIFY_KEY="${WORK_DIR}/release-key-public.pem"
if ! openssl pkey -in "${SIGNING_KEY}" -pubout -out "${VERIFY_KEY}" 2>/dev/null; then
    refuse "the signing key is not a private key openssl can read"
fi

# A dry run works on throwaway copies of the two checkouts, so every
# step below runs for real and neither checkout is changed.
PUB="${PUBLIC_REPO}"
ART="${ARTEFACTS_REPO}"
if [[ ${DRY_RUN} -eq 1 ]]; then
    PUB="${WORK_DIR}/public"
    ART="${WORK_DIR}/release-plane"
    git clone -q "${PUBLIC_REPO}" "${PUB}"
    git clone -q "${ARTEFACTS_REPO}" "${ART}"
    log_dry "working on throwaway copies of the two checkouts"
fi

# -------------------------------------------------------------
# Step 2: the staging tree
# -------------------------------------------------------------

log_step "Step 2/7: extracting ${TAG} into a staging directory"

STAGE_DIR="${WORK_DIR}/stage"
mkdir -p "${STAGE_DIR}"
git -C "${REPO_ROOT}" archive --format=tar "refs/tags/${TAG}" | tar -xf - -C "${STAGE_DIR}"
if [[ ! -d "${STAGE_DIR}/schemas" ]]; then
    log_error "the staging tree has no schemas directory"
    exit 4
fi

SCRUB_EXCLUDE="${STAGE_DIR}/.scrub-exclude"
if [[ -f "${SCRUB_EXCLUDE}" ]]; then
    while IFS= read -r path || [[ -n "${path}" ]]; do
        path="${path%%#*}"
        path="${path%"${path##*[![:space:]]}"}"
        path="${path#"${path%%[![:space:]]*}"}"
        [[ -n "${path}" ]] || continue
        case "/${path}/" in
            */../*|//*) log_error ".scrub-exclude names a path outside the tree: ${path}"; exit 4 ;;
        esac
        if [[ -e "${STAGE_DIR}/${path}" ]]; then
            log_step "  removed from staging: ${path}"
            rm -rf "${STAGE_DIR:?}/${path}"
        fi
    done < "${SCRUB_EXCLUDE}"
    rm -f "${SCRUB_EXCLUDE}"
fi

# -------------------------------------------------------------
# Step 3: checks on the staging tree
# -------------------------------------------------------------

log_step "Step 3/7: leak check, its self-test and schema parse on the staging tree"

for script in check-public-leaks.sh check-public-leaks-positive.sh private-identifiers.sh; do
    if [[ ! -f "${STAGE_DIR}/scripts/preflight/${script}" ]]; then
        log_error "the staging tree has no scripts/preflight/${script}"
        exit 4
    fi
done
if ! ( cd "${STAGE_DIR}" && bash scripts/preflight/check-public-leaks.sh ); then
    log_error "the leak check refused the staging tree; nothing was published"
    exit 4
fi
if ! ( cd "${STAGE_DIR}" && bash scripts/preflight/check-public-leaks-positive.sh ); then
    log_error "the leak check's self-test failed on the staging tree; nothing was published"
    exit 4
fi
if ! python3 - "${STAGE_DIR}" <<'PY'
import pathlib, sys, tomllib
root = pathlib.Path(sys.argv[1]) / "schemas"
files = sorted(root.rglob("*.toml"))
bad = 0
for path in files:
    try:
        with open(path, "rb") as f:
            tomllib.load(f)
    except Exception as exc:
        print(f"does not parse: {path.relative_to(root.parent)}: {exc}", file=sys.stderr)
        bad += 1
if not files:
    print("no schema file in the staging tree", file=sys.stderr)
    bad += 1
print(f"schema files parsed: {len(files) - bad} of {len(files)}", file=sys.stderr)
sys.exit(1 if bad else 0)
PY
then
    log_error "a schema file in the staging tree does not parse; nothing was published"
    exit 4
fi

# -------------------------------------------------------------
# Step 4: one commit on the public main, and the tag
# -------------------------------------------------------------

log_step "Step 4/7: applying the staging tree to the public main"

PUBLIC_BEFORE="$(git -C "${PUB}" rev-parse HEAD)"
(
    cd "${PUB}"
    git reset -q --soft "refs/tags/${PREV_TAG}"

    # The public repository owns its workflow files: keep them as
    # they are, and copy none from the staging tree.
    KEPT_WORKFLOWS="${WORK_DIR}/public-workflows"
    mkdir -p "${KEPT_WORKFLOWS}"
    if [[ -d ".github/workflows" ]]; then
        cp -a ".github/workflows/." "${KEPT_WORKFLOWS}/"
    fi
    find . -mindepth 1 -maxdepth 1 ! -name ".git" -exec rm -rf {} +
    rm -rf "${STAGE_DIR}/.github/workflows"
    cp -a "${STAGE_DIR}/." .
    if [[ -n "$(ls -A "${KEPT_WORKFLOWS}")" ]]; then
        mkdir -p ".github/workflows"
        cp -a "${KEPT_WORKFLOWS}/." ".github/workflows/"
    fi

    git add -A
    if git diff --cached --quiet; then
        log_step "  the public tree equals ${PREV_TAG}; the tag names that commit"
    else
        git commit -q --signoff -m "release ${TAG}"
    fi
    if [[ ${ALLOW_RETAG} -eq 1 ]]; then
        git tag -f "${TAG}" >/dev/null
    else
        git tag "${TAG}"
    fi
)

# -------------------------------------------------------------
# Step 5: the bundle and the channel pointer
# -------------------------------------------------------------

log_step "Step 5/7: bundle from the public tag, channel pointer"

BUNDLE_NAME="evo-catalogue-schemas-${TAG#v}.tar.gz"
BUNDLE_PATH="${WORK_DIR}/${BUNDLE_NAME}"
SIG_PATH="${BUNDLE_PATH}.sig"
git -C "${PUB}" archive --format=tar.gz --prefix="evo-catalogue-schemas-${TAG#v}/" \
    "refs/tags/${TAG}" schemas/ > "${BUNDLE_PATH}"
BUNDLE_SHA256="$(sha256sum "${BUNDLE_PATH}" | awk '{print $1}')"
log_step "  ${BUNDLE_NAME} sha256 ${BUNDLE_SHA256}"

# sign FILE SIGNATURE — sign, then verify with the public half of the
# same key, so a signature that does not verify is found before
# anything is published.
sign() {
    openssl pkeyutl -sign -inkey "${SIGNING_KEY}" -rawin -in "$1" -out "$2"
    if ! openssl pkeyutl -verify -pubin -inkey "${VERIFY_KEY}" -rawin -in "$1" -sigfile "$2" >/dev/null 2>&1; then
        log_error "the signature of $(basename "$1") does not verify"
        exit 4
    fi
}
sign "${BUNDLE_PATH}" "${SIG_PATH}"

POINTER="${ART}/${POINTER_REL}"
ARTEFACTS_BEFORE="$(git -C "${ART}" rev-parse HEAD)"
TS="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
if ! python3 - "${POINTER}" "${TAG#v}" "${TS}" <<'PY'
import pathlib, re, sys
path, version, stamp = pathlib.Path(sys.argv[1]), sys.argv[2], sys.argv[3]
text = path.read_text()
text, n_version = re.subn(r'^schema_set_version = "[^"]*"$', f'schema_set_version = "{version}"', text, flags=re.M)
text, n_stamp = re.subn(r'^updated_at = "[^"]*"$', f'updated_at = "{stamp}"', text, flags=re.M)
if n_version != 1 or n_stamp != 1:
    print(f"the pointer must carry one schema_set_version line and one updated_at line; found {n_version} and {n_stamp}", file=sys.stderr)
    sys.exit(1)
path.write_text(text)
PY
then
    log_error "the channel pointer could not be advanced: ${POINTER_REL}"
    exit 4
fi
sign "${POINTER}" "${POINTER}.sig"
(
    cd "${ART}"
    git add -- "${POINTER_REL}" "${POINTER_REL}.sig"
    if git diff --cached --quiet; then
        log_step "  the pointer already names ${TAG#v} with this time; no commit"
    else
        git commit -q --signoff -m "channels/${CHANNEL}: advance to schema_set_version ${TAG#v}"
    fi
)

# -------------------------------------------------------------
# Step 6: read what is about to be published
# -------------------------------------------------------------

log_step "Step 6/7: reading the commits and the tag about to be published"

# outgoing_base CHECKOUT FALLBACK — what the remote already has.
outgoing_base() {
    if git -C "$1" rev-parse --verify --quiet refs/remotes/origin/main >/dev/null; then
        printf 'refs/remotes/origin/main'
    else
        printf '%s' "$2"
    fi
}
PUBLIC_BASE="$(outgoing_base "${PUB}" "refs/tags/${PREV_TAG}")"
ARTEFACTS_BASE="$(outgoing_base "${ART}" "${ARTEFACTS_BEFORE}")"
if ! bash "${REPO_ROOT}/scripts/release/check-release-commits.sh" \
    --repo "${PUB}" --range "${PUBLIC_BASE}..HEAD" --tag "${TAG}" \
    --name "${RELEASE_COMMIT_NAME}" --email "${RELEASE_COMMIT_EMAIL}"; then
    log_error "the public commit or the tag did not pass; nothing was pushed"
    exit 4
fi
if ! bash "${REPO_ROOT}/scripts/release/check-release-commits.sh" \
    --repo "${ART}" --range "${ARTEFACTS_BASE}..HEAD" \
    --name "${RELEASE_COMMIT_NAME}" --email "${RELEASE_COMMIT_EMAIL}"; then
    log_error "the release-plane commit did not pass; nothing was pushed"
    exit 4
fi

# -------------------------------------------------------------
# Step 7: push
# -------------------------------------------------------------

if [[ ${DRY_RUN} -eq 1 ]]; then
    log_step "Step 7/7: dry run, nothing is pushed and neither checkout was changed"
    log_dry "public main would move ${PUBLIC_BEFORE:0:12} -> $(git -C "${PUB}" rev-parse --short=12 HEAD) (tag ${TAG}):"
    git -C "${PUB}" diff --stat "${PUBLIC_BEFORE}" HEAD >&2 || true
    log_dry "the GitHub release ${TAG} would carry ${BUNDLE_NAME} (sha256 ${BUNDLE_SHA256}) and its signature"
    log_dry "the release plane would get:"
    git -C "${ART}" diff "${ARTEFACTS_BEFORE}" HEAD -- "${POINTER_REL}" >&2 || true
    log_step "Dry run complete: ${TAG} passed every step."
    exit 0
fi

if [[ ${NO_PUSH} -eq 1 ]]; then
    KEEP_DIR="$(mktemp -d -t evo-schemas-bundle-XXXXXX)"
    cp "${BUNDLE_PATH}" "${SIG_PATH}" "${KEEP_DIR}/"
    log_step "Step 7/7: --no-push set; the two checkouts are changed, nothing was pushed"
    log_step "  bundle and signature kept in ${KEEP_DIR}"
    exit 0
fi

log_step "Step 7/7: pushing"
(
    cd "${PUB}"
    if [[ ${PUBLIC_TAG_EXISTS} -eq 1 ]]; then
        # Replacing a published tag rewrites what main pointed at.
        git push --force-with-lease origin main
        git push --force origin "refs/tags/${TAG}:refs/tags/${TAG}"
    else
        git push origin main
        git push origin "refs/tags/${TAG}:refs/tags/${TAG}"
    fi
)

SLUG="$(git -C "${PUB}" remote get-url origin \
    | sed -E 's#.*[:/]([^/]+/[^/.]+)(\.git)?$#\1#')"
if gh release view "${TAG}" --repo "${SLUG}" >/dev/null 2>&1; then
    # The release exists from an earlier attempt: its files must be
    # the ones just built.
    gh release upload "${TAG}" "${BUNDLE_PATH}" "${SIG_PATH}" --repo "${SLUG}" --clobber
    log_step "  GitHub release ${TAG} on ${SLUG}: bundle and signature replaced"
else
    gh release create "${TAG}" "${BUNDLE_PATH}" "${SIG_PATH}" \
        --repo "${SLUG}" \
        --title "${TAG}" \
        --notes "Release ${TAG} of evo-catalogue-schemas. Bundle SHA-256: ${BUNDLE_SHA256}."
    log_step "  GitHub release ${TAG} created on ${SLUG}"
fi

git -C "${ART}" push origin HEAD:refs/heads/main

log_step "Promote complete: ${TAG} published; ${CHANNEL} channel advanced."
