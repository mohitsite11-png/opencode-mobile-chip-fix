#!/usr/bin/env bash
# publish-github-release.sh <apk>: tags the released commit and creates its
# GitHub release with the signed APK attached. Release runs it last, after
# Play took the build, so a failed release spends no version; tags trigger
# nothing. A rerun accepts a tag that already names the commit.
#
# Environment: OC_RELEASE_TAG, GITHUB_SHA, GITHUB_REPOSITORY, GH_TOKEN.
. "$(dirname "$0")/lib.sh"

[ $# -eq 1 ] || die "Usage: publish-github-release.sh <apk>"
tag=$OC_RELEASE_TAG
[[ "$tag" =~ ^android/v[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "Unexpected tag $tag."

existing=$(gh api "repos/$GITHUB_REPOSITORY/git/matching-refs/tags/$tag" \
  --jq ".[] | select(.ref == \"refs/tags/$tag\") | .object.sha")
if [ -z "$existing" ]; then
  gh api "repos/$GITHUB_REPOSITORY/git/refs" -f ref="refs/tags/$tag" -f sha="$GITHUB_SHA" > /dev/null
elif [ "$existing" != "$GITHUB_SHA" ]; then
  die "Tag $tag already names $existing, not $GITHUB_SHA."
fi

# The README links to the latest release's APK, so the release stays a draft until the APK is on it.
if ! gh release view "$tag" -R "$GITHUB_REPOSITORY" > /dev/null 2>&1; then
  gh release create "$tag" -R "$GITHUB_REPOSITORY" --draft --verify-tag --title "Android ${tag#android/}" --generate-notes
fi
gh release upload "$tag" "$1" -R "$GITHUB_REPOSITORY" --clobber
gh release edit "$tag" -R "$GITHUB_REPOSITORY" --draft=false --latest
echo "https://github.com/$GITHUB_REPOSITORY/releases/tag/$tag" >> "$GITHUB_STEP_SUMMARY"
