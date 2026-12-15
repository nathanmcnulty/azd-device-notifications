#!/usr/bin/env bash
set -euo pipefail

package="azd-device-notifications-function-$RELEASE_VERSION"
source="azd-device-notifications-$RELEASE_VERSION-source.tar.gz"
assets=(release/*)
if (( ${#assets[@]} != 4 )); then
  echo 'Expected exactly the source archive, Function ZIP, SBOM, and checksums.' >&2
  exit 1
fi

for asset in "release/$source" "release/$package.zip" "release/$package.spdx.json" release/SHA256SUMS; do
  test -s "$asset"
  gh attestation verify "$asset" --repo "$GITHUB_REPOSITORY" \
    --signer-workflow "$GITHUB_REPOSITORY/.github/workflows/release.yml" \
    --source-ref "$GITHUB_REF" --source-digest "$GITHUB_SHA" --deny-self-hosted-runners
done

(cd release && sha256sum --check --strict SHA256SUMS)
