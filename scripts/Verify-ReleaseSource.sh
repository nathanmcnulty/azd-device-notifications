#!/usr/bin/env bash
# Adapted from the Verified ID and azd-reference signed tag verification contract.
set -euo pipefail

head_commit="$(git rev-parse --verify 'HEAD^{commit}')"
if [[ "$head_commit" != "$GITHUB_SHA" ]]; then
  echo 'Checkout does not match the workflow commit.' >&2
  exit 1
fi

current_default_branch="$(gh api "repos/$GITHUB_REPOSITORY" |
  jq -er '.default_branch | select(type == "string" and length > 0)')"
git check-ref-format "refs/heads/$current_default_branch"
if [[ "$current_default_branch" != "$DEFAULT_BRANCH" ]]; then
  echo 'The default branch name changed after the workflow was dispatched.' >&2
  exit 1
fi

encoded_branch="$(jq -nr --arg branch "$current_default_branch" '$branch | @uri')"
gh api "repos/$GITHUB_REPOSITORY/git/ref/heads/$encoded_branch" |
  jq -e --arg ref "refs/heads/$current_default_branch" --arg sha "$GITHUB_SHA" \
    '.ref == $ref and .object.type == "commit" and .object.sha == $sha' >/dev/null ||
  { echo 'Release artifacts require the current default-branch revision.' >&2; exit 1; }

if [[ "$GITHUB_REF" == "refs/heads/$DEFAULT_BRANCH" && "$PUBLISH" == false ]]; then
  exit 0
fi

if [[ "$GITHUB_REPOSITORY" != nathanmcnulty/azd-device-notifications ||
      "$GITHUB_REF_PROTECTED" != true || "$GITHUB_REF" != "refs/tags/$RELEASE_VERSION" ||
      "$RELEASE_VERSION" != v* || "$RELEASE_VERSION" == */* || "$RELEASE_VERSION" == v1.0.0 ]]; then
  echo 'Release requires an exact protected version tag for a future release.' >&2
  exit 1
fi
git check-ref-format "$GITHUB_REF"

encoded_tag="$(jq -nr --arg tag "$RELEASE_VERSION" '$tag | @uri')"
tag_sha="$(gh api "repos/$GITHUB_REPOSITORY/git/ref/tags/$encoded_tag" |
  jq -er --arg ref "$GITHUB_REF" '
    select(.ref == $ref and .object.type == "tag")
    | .object.sha | select(type == "string" and test("^[0-9a-f]{40}$"))
  ')"
gh api "repos/$GITHUB_REPOSITORY/git/tags/$tag_sha" |
  jq -e --arg tag "$RELEASE_VERSION" --arg sha "$tag_sha" --arg commit "$GITHUB_SHA" '
    .sha == $sha and .tag == $tag and .verification.verified == true and
    .object.type == "commit" and .object.sha == $commit
  ' >/dev/null ||
  { echo 'GitHub did not verify the exact signed annotated tag for this commit.' >&2; exit 1; }

if [[ "$(git rev-parse --verify "${GITHUB_REF}^{tag}")" != "$tag_sha" ||
      "$(git rev-parse --verify "${GITHUB_REF}^{commit}")" != "$GITHUB_SHA" ||
      "${EXPECTED_TAG_SHA-$tag_sha}" != "$tag_sha" ]]; then
  echo 'Verified tag does not match the checkout or the tag used to build the assets.' >&2
  exit 1
fi

echo "tag_sha=$tag_sha" >> "$GITHUB_OUTPUT"
