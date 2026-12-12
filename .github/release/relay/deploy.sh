#!/usr/bin/env bash
# deploy.sh <dev|production> <dir> <sha256>: deploys the relay Worker from the build job's bundle (index.js from
# `wrangler deploy --dry-run`) with the wrangler CLI locked in wrangler/package-lock.json.
#
# The build job has no secrets, so the bundle is untrusted by design: its code can change freely. Everything else
# about the Worker is the complete pinned wrangler.json in targets/<stage>/, so nothing in the artifact can name
# another Worker, host or binding.
#
# The stage's secrets are copied from AWS Secrets Manager (opencode-mobile/<stage>/<NAME>) into a private
# temporary file that wrangler reads and that is deleted on exit.
set -euo pipefail

die() {
  echo "::error::$*" >&2
  exit 1
}

stage=$1
src=$(cd "$2" && pwd)
digest=$3
release=$(cd "$(dirname "$0")" && pwd)

# Pinned here and in the token issuer's config (anomalyco/secrets).
case "$stage" in
  dev)
    account=d8e944f537ceef3f06a5bd3aec1d7a53
    names="SEAL_KEY FCM_CLIENT_EMAIL FCM_PRIVATE_KEY"
    ;;
  production)
    account=15d29c8639fd3733b1b5486a2acfd968
    # SEAL_KEY and the APNs secrets exist only on the live Worker and can't be read back; a deploy keeps them.
    names="FCM_CLIENT_EMAIL FCM_PRIVATE_KEY"
    ;;
  *) die "Unknown stage: $stage" ;;
esac
target="$release/targets/$stage/wrangler.json"

: "${CLOUDFLARE_API_TOKEN:?Set CLOUDFLARE_API_TOKEN}"

[ "$(cd "$src" && find . -mindepth 1)" = ./index.js ] || die "The artifact must hold only index.js"
[ "$(sha256sum "$src/index.js" | cut -c1-64)" = "$digest" ] || die "index.js is not the bundle the build job reported"

wrangler="$release/wrangler/node_modules/.bin/wrangler"
[ -x "$wrangler" ] || die "Install the pinned wrangler CLI first: npm ci --ignore-scripts in .github/release/relay/wrangler"

umask 077
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

for name in $names; do
  aws secretsmanager get-secret-value --region us-east-1 --secret-id "opencode-mobile/$stage/$name" --output json |
    jq --arg name "$name" '{($name): .SecretString}'
done | jq -s add > "$work/secrets.json"
jq -e --argjson count "$(wc -w <<< "$names")" 'length == $count and all(.[]; type == "string" and length > 0)' \
  "$work/secrets.json" > /dev/null ||
  die "Could not read every Worker secret for $stage"

# wrangler needs only the Cloudflare token.
unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN

cp "$src/index.js" "$work/index.js"
cp "$target" "$work/wrangler.json"

export CLOUDFLARE_ACCOUNT_ID=$account
cd "$work"
"$wrangler" deploy --config wrangler.json --no-bundle --secrets-file secrets.json
