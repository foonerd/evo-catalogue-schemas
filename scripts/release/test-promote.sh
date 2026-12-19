#!/usr/bin/env bash
#
# test-promote.sh — run promote.sh end to end against stand-ins.
#
# Nothing here reaches a network or a real repository. The test builds,
# in a temporary directory:
#
#   - a copy of this working tree as a repository with a release tag;
#   - a stand-in public repository and a stand-in release-plane
#     repository, each a bare "origin" and a checkout of it;
#   - a signing key made for this run, a stand-in private identifier
#     list, and a stand-in `gh` that records what it is asked to do.
#
# It then asserts what promote.sh does and refuses:
#
#   - a dry run passes every step and changes neither checkout, neither
#     origin, and creates no release;
#   - --no-push changes the two checkouts and no origin: one commit on
#     the public main with the release identity (the checkout and the
#     environment are set to another one), the tag, the public workflow
#     files kept and none copied from the tree, the pointer advanced,
#     both signatures verifying;
#   - a full run pushes main and the tag, creates the release with the
#     bundle built from the public tag, and pushes the pointer;
#   - an existing tag refuses without --allow-retag and is replaced with
#     it, the release files replaced too;
#   - each refusal happens for its stated reason and leaves both origins
#     as they were.
#
# Each stand-in sample is put together here, at run time, so that no
# file of this repository carries a string a stand-in class matches.
#
# Exits 0 when every assertion holds.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/schemas-promote-test.XXXXXX")"
# shellcheck disable=SC2317,SC2329  # invoked via the EXIT trap
cleanup() { rm -rf "${WORK}"; }
trap cleanup EXIT

OUT="${WORK}/out.txt"
OK=0
FAIL=0
ok()   { OK=$((OK + 1)); echo "ok: $1"; }
fail() { FAIL=$((FAIL + 1)); echo "FAIL: $1" >&2; sed 's/^/    | /' "${OUT}" >&2; }
# check WHAT CONDITION... — one assertion.
check() {
    local what="$1"; shift
    if "$@"; then ok "${what}"; else fail "${what}"; fi
}

# No ambient identity or configuration may help: the environment names
# another identity, and promote.sh must not use it.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
OTHER_NAME="Someone Else"
OTHER_EMAIL="other@example.invalid"
export GIT_AUTHOR_NAME="${OTHER_NAME}" GIT_AUTHOR_EMAIL="${OTHER_EMAIL}"
export GIT_COMMITTER_NAME="${OTHER_NAME}" GIT_COMMITTER_EMAIL="${OTHER_EMAIL}"

WANT_NAME="$(sed -n 's/^RELEASE_COMMIT_NAME="\(.*\)"$/\1/p' "${REPO_ROOT}/scripts/release/promote.sh")"
WANT_EMAIL="$(sed -n 's/^RELEASE_COMMIT_EMAIL="\(.*\)"$/\1/p' "${REPO_ROOT}/scripts/release/promote.sh")"
if [[ -z "${WANT_NAME}" || -z "${WANT_EMAIL}" ]]; then
    echo "test-promote: promote.sh names no release identity" >&2
    exit 1
fi

SAMPLE="qq-fixture-$((3 + 4))"
LIST="${WORK}/list.tsv"
printf '%s\t%s\t%s\n' "Stand-in class" 'qq-fixture-[0-9]+' "${SAMPLE}" > "${LIST}"
export EVO_PRIVATE_IDENTIFIER_LIST="${LIST}"

KEY="${WORK}/key.pem"
PUBKEY="${WORK}/key-public.pem"
openssl genpkey -algorithm ed25519 -out "${KEY}" 2>/dev/null
openssl pkey -in "${KEY}" -pubout -out "${PUBKEY}" 2>/dev/null

# The stand-in gh: records each call, keeps the files it is handed.
GH_DIR="${WORK}/gh"
mkdir -p "${GH_DIR}/bin" "${GH_DIR}/state"
cat > "${GH_DIR}/bin/gh" <<'EOF'
#!/usr/bin/env bash
state="${GH_STANDIN_STATE:?}"
echo "$*" >> "${state}/calls.log"
case "${1:-} ${2:-}" in
    "release view")
        [[ -e "${state}/release-${3}" ]]
        ;;
    "release create"|"release upload")
        : > "${state}/release-${3}"
        for arg in "$@"; do
            if [[ -f "${arg}" ]]; then cp "${arg}" "${state}/"; fi
        done
        ;;
    *) exit 1 ;;
esac
EOF
chmod 755 "${GH_DIR}/bin/gh"
export GH_STANDIN_STATE="${GH_DIR}/state"
export PATH="${GH_DIR}/bin:${PATH}"

PREV="v9.9.9.8"
TAG="v9.9.9.9"
ENG="${WORK}/eng"
PUB="${WORK}/public"
ART="${WORK}/release-plane"

# build — a fresh set of stand-in repositories.
build() {
    rm -rf "${ENG}" "${PUB}" "${ART}" "${WORK}/public-origin.git" "${WORK}/release-plane-origin.git" \
        "${GH_DIR}/state"
    mkdir -p "${GH_DIR}/state"

    # This working tree, as it stands, becomes the release.
    mkdir -p "${ENG}"
    ( cd "${REPO_ROOT}" && git ls-files -co --exclude-standard -z ) \
        | ( cd "${REPO_ROOT}" && xargs -0 -I{} sh -c 'if [ -f "$1" ]; then mkdir -p "$2/$(dirname "$1")" && cp -p "$1" "$2/$1"; fi' _ {} "${ENG}" )
    git -C "${ENG}" init -q -b main
    git -C "${ENG}" add -A
    git -C "${ENG}" commit -q -m "the tree under test"
    git -C "${ENG}" tag "${TAG}"

    git init -q --bare -b main "${WORK}/public-origin.git"
    git clone -q "${WORK}/public-origin.git" "${PUB}" 2>/dev/null
    git -C "${PUB}" config user.name "${OTHER_NAME}"
    git -C "${PUB}" config user.email "${OTHER_EMAIL}"
    mkdir -p "${PUB}/.github/workflows" "${PUB}/schemas"
    echo "name: public-only" > "${PUB}/.github/workflows/public-only.yml"
    echo "# previous release" > "${PUB}/schemas/previous-only.toml"
    echo "previous" > "${PUB}/README.md"
    git -C "${PUB}" add -A
    git -C "${PUB}" commit -q -m "release ${PREV}"
    git -C "${PUB}" tag "${PREV}"
    git -C "${PUB}" push -q origin main "${PREV}"

    git init -q --bare -b main "${WORK}/release-plane-origin.git"
    git clone -q "${WORK}/release-plane-origin.git" "${ART}" 2>/dev/null
    git -C "${ART}" config user.name "${OTHER_NAME}"
    git -C "${ART}" config user.email "${OTHER_EMAIL}"
    mkdir -p "${ART}/channels"
    printf '%s\n' '# channel pointer' 'channel = "dev"' 'updated_at = "2000-01-01T00:00:00Z"' \
        "schema_set_version = \"${PREV#v}\"" > "${ART}/channels/dev.toml"
    git -C "${ART}" add -A
    git -C "${ART}" commit -q -m "seed"
    git -C "${ART}" push -q origin main
}

# promote ARGS... — the copy of promote.sh inside the stand-in release tree.
promote() {
    local rc=0
    bash "${ENG}/scripts/release/promote.sh" \
        --tag "${TAG}" --public-repo "${PUB}" --artefacts-repo "${ART}" \
        --channel dev --signing-key "${KEY}" "$@" >"${OUT}" 2>&1 || rc=$?
    echo "${rc}"
}

head_of()   { git -C "$1" rev-parse HEAD; }
origin_of() { git --git-dir="$1" rev-parse --verify --quiet "${2:-refs/heads/main}" 2>/dev/null || true; }
verifies()  { openssl pkeyutl -verify -pubin -inkey "${PUBKEY}" -rawin -in "$1" -sigfile "$2" >/dev/null 2>&1; }
gh_calls()  { [[ -f "${GH_DIR}/state/calls.log" ]] && grep -c '' "${GH_DIR}/state/calls.log" || echo 0; }
# origins_unchanged PUBLIC_MAIN RELEASE_PLANE_MAIN — and no tag, no release.
origins_unchanged() {
    [[ "$(origin_of "${WORK}/public-origin.git")" == "$1" ]] \
        && [[ "$(origin_of "${WORK}/release-plane-origin.git")" == "$2" ]] \
        && [[ -z "$(origin_of "${WORK}/public-origin.git" "refs/tags/${TAG}")" ]] \
        && [[ "$(gh_calls)" == "0" ]]
}

# --- a dry run ---------------------------------------------------------
build
P0="$(head_of "${PUB}")"; A0="$(head_of "${ART}")"
rc="$(promote --dry-run)"
check "dry run: passes every step" test "${rc}" = 0
check "dry run: says it passed" grep -Fq "Dry run complete: ${TAG} passed every step." "${OUT}"
check "dry run: the leak check and its self-test ran on the staging tree" \
    test "$(grep -c '^OK: public-leak scan clean' "${OUT}")|$(grep -c '^positive-control: .* caught' "${OUT}")" = "1|1"
check "dry run: the commit and the tag were read" \
    grep -Eq "release-commit check: clean \(1 commits in .*lightweight tag" "${OUT}"
check "dry run: the public checkout is unchanged" \
    test "$(head_of "${PUB}")|$(git -C "${PUB}" status --porcelain)|$(git -C "${PUB}" tag --list "${TAG}")" = "${P0}||"
check "dry run: the release-plane checkout is unchanged" \
    test "$(head_of "${ART}")|$(git -C "${ART}" status --porcelain)" = "${A0}|"
check "dry run: neither origin changed and no release was created" origins_unchanged "${P0}" "${A0}"
check "dry run: the release tree is still clean" test -z "$(git -C "${ENG}" status --porcelain)"

# --- no push -----------------------------------------------------------
build
P0="$(head_of "${PUB}")"; A0="$(head_of "${ART}")"
rc="$(promote --no-push)"
check "no push: exit 0" test "${rc}" = 0
check "no push: one commit on the public main, on top of the previous tag" \
    test "$(git -C "${PUB}" rev-list --count "${P0}..HEAD")|$(git -C "${PUB}" rev-parse HEAD~1)" = "1|${P0}"
check "no push: the public commit carries the release identity, not the checkout's or the environment's" \
    test "$(git -C "${PUB}" show -s --format='%an|%ae|%cn|%ce|%s' HEAD)" \
        = "${WANT_NAME}|${WANT_EMAIL}|${WANT_NAME}|${WANT_EMAIL}|release ${TAG}"
check "no push: the sign-off line carries the release identity" \
    test "$(git -C "${PUB}" show -s --format='%(trailers:key=Signed-off-by,valueonly)' HEAD | head -n 1)" \
        = "${WANT_NAME} <${WANT_EMAIL}>"
check "no push: the tag names the new commit" \
    test "$(git -C "${PUB}" rev-parse "refs/tags/${TAG}^{commit}")" = "$(head_of "${PUB}")"
check "no push: the public workflow file is kept and none is copied from the tree" \
    test "$(git -C "${PUB}" ls-files .github/workflows | tr '\n' ' ')" = ".github/workflows/public-only.yml "
check "no push: a file only the previous release had is gone" \
    test ! -e "${PUB}/schemas/previous-only.toml"
# The published tree is the tagged tree, workflow files aside.
tree_equal() {
    diff <(git -C "${ENG}" ls-tree -r "refs/tags/${TAG}" | grep -v $'\t.github/workflows/') \
         <(git -C "${PUB}" ls-tree -r HEAD | grep -v $'\t.github/workflows/') >/dev/null
}
check "no push: the public tree is the tagged tree, workflow files aside" tree_equal
check "no push: the pointer names the new version" \
    grep -Fxq "schema_set_version = \"${TAG#v}\"" "${ART}/channels/dev.toml"
check "no push: the pointer's time was advanced" \
    test "$(grep -c '2000-01-01T00:00:00Z' "${ART}/channels/dev.toml")" = 0
check "no push: the pointer's signature verifies" verifies "${ART}/channels/dev.toml" "${ART}/channels/dev.toml.sig"
check "no push: one release-plane commit with the release identity" \
    test "$(git -C "${ART}" rev-list --count "${A0}..HEAD")|$(git -C "${ART}" show -s --format='%an|%ae|%cn|%ce' HEAD)" \
        = "1|${WANT_NAME}|${WANT_EMAIL}|${WANT_NAME}|${WANT_EMAIL}"
check "no push: both commits were read before the exit" \
    test "$(grep -c 'release-commit check: clean (1 commits in' "${OUT}")" = 2
check "no push: neither origin changed and no release was created" origins_unchanged "${P0}" "${A0}"
KEPT="$(sed -n 's/.*bundle and signature kept in \(.*\)$/\1/p' "${OUT}")"
check "no push: the kept bundle's signature verifies" \
    verifies "${KEPT}/evo-catalogue-schemas-${TAG#v}.tar.gz" "${KEPT}/evo-catalogue-schemas-${TAG#v}.tar.gz.sig"
[[ -n "${KEPT}" && "${KEPT}" == */evo-schemas-bundle-* ]] && rm -rf "${KEPT}"

# --- a full run --------------------------------------------------------
build
# With git's own trace on, the output names every git command run.
export GIT_TRACE=1
rc="$(promote)"
unset GIT_TRACE
check "full run: exit 0" test "${rc}" = 0
check "full run: the public origin's main is the new commit" \
    test "$(origin_of "${WORK}/public-origin.git")" = "$(head_of "${PUB}")"
check "full run: the public origin has the tag on that commit" \
    test "$(git --git-dir="${WORK}/public-origin.git" rev-parse "refs/tags/${TAG}^{commit}")" = "$(head_of "${PUB}")"
check "full run: the release-plane origin has the pointer commit" \
    test "$(origin_of "${WORK}/release-plane-origin.git")" = "$(head_of "${ART}")"
check "full run: the release was created on the public repository, with bundle and signature" \
    grep -Eq "^release create ${TAG} .*evo-catalogue-schemas-${TAG#v}\.tar\.gz .*evo-catalogue-schemas-${TAG#v}\.tar\.gz\.sig --repo [^ ]*/public-origin " \
        "${GH_DIR}/state/calls.log"
BUNDLE="${GH_DIR}/state/evo-catalogue-schemas-${TAG#v}.tar.gz"
check "full run: the released bundle's signature verifies" verifies "${BUNDLE}" "${BUNDLE}.sig"
check "full run: the released bundle is the schemas directory of the public tag, and nothing else" \
    test "$(tar -tzf "${BUNDLE}" | grep -vc "^evo-catalogue-schemas-${TAG#v}/schemas/")|$(tar -tzf "${BUNDLE}" | grep -c '\.toml$')" \
        = "1|$(git -C "${PUB}" ls-files 'schemas/*.toml' 'schemas/**/*.toml' | sort -u | grep -c '')"
check "full run: the released bundle was built from the public tag" \
    test "$(gzip -dc "${BUNDLE}" | git get-tar-commit-id)" = "$(head_of "${PUB}")"
check "full run: main, the tag and the pointer were pushed, and no push was forced" \
    test "$(grep -cE 'trace: built-in: git push ' "${OUT}")|$(grep -cE 'trace: built-in: git push .*--force' "${OUT}")" = "3|0"

# --- the tag exists already --------------------------------------------
P1="$(origin_of "${WORK}/public-origin.git")"; A1="$(origin_of "${WORK}/release-plane-origin.git")"
rc="$(promote)"
check "existing tag, no --allow-retag: refused as a precondition" test "${rc}" = 3
check "existing tag, no --allow-retag: for that reason" grep -Fq "replacing it needs --allow-retag" "${OUT}"
check "existing tag, no --allow-retag: both origins as they were" \
    test "$(origin_of "${WORK}/public-origin.git")|$(origin_of "${WORK}/release-plane-origin.git")" = "${P1}|${A1}"
echo "# a later change" >> "${ENG}/README.md"
git -C "${ENG}" commit -q -am "a later change"
git -C "${ENG}" tag -f "${TAG}" >/dev/null
rc="$(promote --allow-retag)"
check "existing tag with --allow-retag: exit 0" test "${rc}" = 0
check "existing tag with --allow-retag: the origin's tag names the new commit" \
    test "$(git --git-dir="${WORK}/public-origin.git" rev-parse "refs/tags/${TAG}^{commit}")|$(test "$(head_of "${PUB}")" != "${P1}" && echo moved)" \
        = "$(head_of "${PUB}")|moved"
check "existing tag with --allow-retag: the release files were replaced, not left" \
    grep -Eq "^release upload ${TAG} .* --clobber" "${GH_DIR}/state/calls.log"
check "existing tag with --allow-retag: the public main is still one commit on the previous tag" \
    test "$(git -C "${PUB}" rev-list --count "refs/tags/${PREV}..HEAD")" = 1
check "existing tag with --allow-retag: the origin's main is that commit, and the replaced one is gone from it" \
    test "$(origin_of "${WORK}/public-origin.git")|$(git --git-dir="${WORK}/public-origin.git" rev-list --count "refs/tags/${PREV}..refs/heads/main")" \
        = "$(head_of "${PUB}")|1"

# --- refusals ----------------------------------------------------------
# refusal WHAT EXIT REASON ARGS... — and both origins, and gh, untouched.
refusal() {
    local what="$1" want="$2" reason="$3"; shift 3
    local p a rc
    p="$(origin_of "${WORK}/public-origin.git")"; a="$(origin_of "${WORK}/release-plane-origin.git")"
    rc="$(promote "$@")"
    if [[ "${rc}" != "${want}" ]]; then
        fail "${what}: expected exit ${want}, got ${rc}"
    elif ! grep -Fq -- "${reason}" "${OUT}"; then
        fail "${what}: refused, but not for that reason (${reason})"
    elif grep -Fq -- "${SAMPLE}" "${OUT}" && [[ "${what}" != *"leak check"* ]]; then
        fail "${what}: the matching text was printed"
    elif ! origins_unchanged "${p}" "${a}"; then
        fail "${what}: refused, but an origin changed or a release was created"
    else
        ok "${what}"
    fi
}

build
rc=0
env -u EVO_PRIVATE_IDENTIFIER_LIST bash "${ENG}/scripts/release/promote.sh" --tag "${TAG}" \
    --public-repo "${PUB}" --artefacts-repo "${ART}" --channel dev --signing-key "${KEY}" >"${OUT}" 2>&1 || rc=$?
check "no private identifier list: refused before anything is built" \
    test "${rc}|$(grep -c 'EVO_PRIVATE_IDENTIFIER_LIST must name' "${OUT}")|$(grep -c 'Step 2/7' "${OUT}")" = "3|1|0"

build
echo "garbage" > "${WORK}/not-a-key.pem"
rc=0
bash "${ENG}/scripts/release/promote.sh" --tag "${TAG}" --public-repo "${PUB}" --artefacts-repo "${ART}" \
    --channel dev --signing-key "${WORK}/not-a-key.pem" >"${OUT}" 2>&1 || rc=$?
check "a signing key that is no key: refused before either checkout is changed" \
    test "${rc}|$(grep -c 'not a private key openssl can read' "${OUT}")|$(git -C "${PUB}" tag --list "${TAG}")" = "3|1|"

build
sed -i '/^schema_set_version/d' "${ART}/channels/dev.toml"
git -C "${ART}" commit -q -am "pointer without its version line"
git -C "${ART}" push -q origin main
refusal "a pointer without its version line" 3 "must carry exactly one schema_set_version line"
check "a pointer without its version line: the public checkout was not changed" \
    test -z "$(git -C "${PUB}" tag --list "${TAG}")"

build
echo "local" > "${PUB}/local-change.txt"
refusal "a public checkout with uncommitted changes" 3 "the public checkout has uncommitted changes"

build
git -C "${ENG}" commit -q --allow-empty -m "past the tag"
refusal "a tag that is not at HEAD" 3 "does not point at HEAD"

build
refusal "a previous tag that does not exist" 3 "does not exist in the public checkout" --prev-tag v9.9.9.1

build
refusal "the release tag given as its own previous tag" 3 "is the release tag itself" --prev-tag "${TAG}"

build
git -C "${PUB}" tag v9.9.9.10
refusal "a previous tag that sorts after the release" 3 "sorts after ${TAG}" --prev-tag v9.9.9.10

build
refusal "a previous tag that is not a release tag" 2 "is not a release tag" --prev-tag not-a-tag

build
rc=0
bash "${ENG}/scripts/release/promote.sh" --tag "${TAG}" --public-repo "${PUB}" --artefacts-repo "${ART}" \
    --channel dev --signing-key "${KEY}" --no-such-option >"${OUT}" 2>&1 || rc=$?
check "an unknown option: usage error" test "${rc}" = 2

# A private identifier in the tagged tree: the leak check on the staging
# tree refuses, and nothing is committed anywhere.
build
printf '# %s\n' "${SAMPLE}" >> "${ENG}/schemas/$(cd "${ENG}/schemas" && find . -name '*.toml' | sort | head -n 1)"
git -C "${ENG}" commit -q -am "a private identifier in a schema"
git -C "${ENG}" tag -f "${TAG}" >/dev/null
P0="$(head_of "${PUB}")"
refusal "a private identifier in the tagged tree: the leak check refuses" 4 "the leak check refused the staging tree"
check "a private identifier in the tagged tree: reported by its class" grep -Fq "=== Stand-in class ===" "${OUT}"
check "a private identifier in the tagged tree: the public checkout was not changed" \
    test "$(head_of "${PUB}")|$(git -C "${PUB}" tag --list "${TAG}")" = "${P0}|"

# A working-voice identifier in a top-level document refuses as well.
build
# Put together here, so that this file does not carry the sample.
echo "see ADR-$((1000 + 161))" >> "${ENG}/README.md"
git -C "${ENG}" commit -q -am "a decision-record number in the README"
git -C "${ENG}" tag -f "${TAG}" >/dev/null
refusal "a decision-record number in the tagged tree: the leak check refuses" 4 "the leak check refused the staging tree"

# A schema that does not parse.
build
echo "this is = not [ toml" > "${ENG}/schemas/broken.toml"
git -C "${ENG}" add -A
git -C "${ENG}" commit -q -m "a schema that does not parse"
git -C "${ENG}" tag -f "${TAG}" >/dev/null
refusal "a schema that does not parse" 4 "a schema file in the staging tree does not parse"

# A commit by another identity waiting in the release-plane checkout:
# it would be pushed with the pointer, so the check must stop the push.
build
echo "note" > "${ART}/note.txt"
git -C "${ART}" add -A
git -C "${ART}" commit -q -m "left by someone"
refusal "a commit by another identity in the release-plane checkout" 4 \
    "the release-plane commit did not pass; nothing was pushed"
check "a commit by another identity: named as the reason" \
    grep -Fq "the author is not the release identity" "${OUT}"

# A private identifier in a release-plane commit message that is waiting.
build
echo "note" > "${ART}/note.txt"
git -C "${ART}" add -A
GIT_AUTHOR_NAME="${WANT_NAME}" GIT_AUTHOR_EMAIL="${WANT_EMAIL}" \
    GIT_COMMITTER_NAME="${WANT_NAME}" GIT_COMMITTER_EMAIL="${WANT_EMAIL}" \
    git -C "${ART}" commit -q -m "cut on ${SAMPLE}"
refusal "a private identifier in a waiting release-plane commit message" 4 \
    "the message carries a private identifier (Stand-in class)"

# No script of this directory may skip the private classes.
if grep -l -- '--public-classes-only' "${REPO_ROOT}"/scripts/release/*.sh 2>/dev/null \
    | grep -v '/test-promote\.sh$' | grep -q .; then
    : > "${OUT}"
    fail "a release script passes --public-classes-only"
else
    ok "no release script skips the private classes"
fi

echo "promote fixture: ${OK} ok, ${FAIL} fail"
[[ ${FAIL} -eq 0 ]]
