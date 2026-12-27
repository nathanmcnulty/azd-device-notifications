#!/usr/bin/env bash
set -euo pipefail

package="azd-device-notifications-function-$RELEASE_VERSION"
source="azd-device-notifications-$RELEASE_VERSION-source.tar.gz"
assets=(release/*)
expected=("release/$source" "release/$package.zip" "release/$package.spdx.json" release/SHA256SUMS)
notice="$(python3 scripts/solution_release.py --template-notice "${RELEASE_VERSION#v}" "$GITHUB_SHA")"
if [[ -n "$notice" ]]; then
  notice_asset=release/azd-solution-update.json
  printf '%s\n' "$notice" | cmp -- "$notice_asset"
  (cd release && sha256sum azd-solution-update.json | grep -Fx -f - SHA256SUMS >/dev/null)
  expected+=("$notice_asset")
fi
if (( ${#assets[@]} != ${#expected[@]} )); then
  echo 'The release does not contain exactly the expected build assets.' >&2
  exit 1
fi

for asset in "${expected[@]}"; do
  test -s "$asset"
  gh attestation verify "$asset" --repo "$GITHUB_REPOSITORY" \
    --signer-workflow "$GITHUB_REPOSITORY/.github/workflows/release.yml" \
    --source-ref "$GITHUB_REF" --source-digest "$GITHUB_SHA" --deny-self-hosted-runners
done

(cd release && sha256sum --check --strict SHA256SUMS)
