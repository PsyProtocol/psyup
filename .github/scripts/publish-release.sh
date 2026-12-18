#!/usr/bin/env bash
# Never replace published assets. Resume only drafts marked by this workflow.
set -euo pipefail

: "${RELEASE_TAG:?RELEASE_TAG is required}"
: "${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is required}"
: "${DIST_DIR:=dist}"
: "${WORKFLOW_OWNER:=psyup-release-workflow}"
: "${STAGE_DIR:=${RUNNER_TEMP:-/tmp}}"
mkdir -p "$STAGE_DIR"
GH="${GH:-gh}"
JQ="${JQ:-jq}"
SENTINEL="<!-- ${WORKFLOW_OWNER} -->"

cd "$DIST_DIR"

[[ $GITHUB_REPOSITORY == PsyProtocol/psyup && $RELEASE_TAG =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]
assets=(psy-{node,compiler,services}-"$RELEASE_TAG"-{x86_64,aarch64}-{unknown-linux-gnu,apple-darwin}.tar.gz)
sha256sum "${assets[@]}" | LC_ALL=C sort > "$STAGE_DIR/expected-checksums"
LC_ALL=C sort SHA256SUMS | diff -u "$STAGE_DIR/expected-checksums" -
assets+=(SHA256SUMS release-manifest.json)
"$JQ" -e --arg tag "$RELEASE_TAG" '.tag == $tag' release-manifest.json >/dev/null
payload=$PWD

release_json="${STAGE_DIR}/release-${RELEASE_TAG}.json"
if "$GH" release view "$RELEASE_TAG" --repo "$GITHUB_REPOSITORY" \
      --json isDraft,body > "$release_json" 2>/dev/null; then
  is_draft="$("$JQ" -r .isDraft "$release_json")"
  if [[ "$is_draft" != "true" ]]; then
    echo "error: release ${RELEASE_TAG} already exists and is published; semver assets are immutable" >&2
    exit 1
  fi
  body="$("$JQ" -r .body "$release_json")"
  if ! grep -qF "$SENTINEL" <<<"$body"; then
    echo "error: existing draft release ${RELEASE_TAG} is not owned by this workflow; refusing to mutate" >&2
    exit 1
  fi
  echo "resuming owned draft ${RELEASE_TAG}"
else
  "$GH" release create "$RELEASE_TAG" --repo "$GITHUB_REPOSITORY" \
    --verify-tag --draft --title "PsyUp ${RELEASE_TAG}" --generate-notes
  existing_body="$("$GH" release view "$RELEASE_TAG" --repo "$GITHUB_REPOSITORY" \
    --json body -q .body)"
  "$GH" release edit "$RELEASE_TAG" --repo "$GITHUB_REPOSITORY" \
    --notes "${SENTINEL}

${existing_body}"
fi

# Safe to clobber: at this point the release is always a draft (freshly created
# or a verified owned draft), so no published asset is ever replaced.
"$GH" release upload "$RELEASE_TAG" "${assets[@]}" --clobber --repo "$GITHUB_REPOSITORY"

# Post-upload verification before finalizing publication.
verify_dir="$(mktemp -d)"
trap 'rm -rf "$verify_dir"' EXIT
"$GH" release download "$RELEASE_TAG" --repo "$GITHUB_REPOSITORY" \
  --dir "$verify_dir" --clobber
(
  cd "$verify_dir"
  printf '%s\n' "${assets[@]}" | LC_ALL=C sort > "${STAGE_DIR}/expected-release-assets"
  printf '%s\n' * | LC_ALL=C sort > "${STAGE_DIR}/actual-release-assets"
  diff -u "${STAGE_DIR}/expected-release-assets" "${STAGE_DIR}/actual-release-assets"
  cmp "$payload/SHA256SUMS" SHA256SUMS
  cmp "$payload/release-manifest.json" release-manifest.json
  sha256sum --check SHA256SUMS
)

"$GH" release edit "$RELEASE_TAG" --repo "$GITHUB_REPOSITORY" --draft=false
echo "published ${RELEASE_TAG}"