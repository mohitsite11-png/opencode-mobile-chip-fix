#!/bin/zsh
# Ship an Xcode Cloud build to TestFlight when Xcode Cloud's own export fails.
#
#   scripts/testflight-upload.sh            the newest failed run of the Default workflow
#   scripts/testflight-upload.sh 276        that build number
#
# Xcode Cloud's archive succeeds even when its signing export fails (as from
# build 274: its signing service returned 502). This downloads the run's
# archive, stamps its Xcode Cloud build number into the app and extensions,
# signs and uploads it with the "OpenCode TestFlight Admin" App Store Connect
# API key, waits for processing, then adds it to the External and Twitter groups
# and submits it for beta review.
#
# Needs: asc, 2password (the key is in 1Password, Automation vault; it's only
# ever on disk in a private temp file during the export), and Xcode 27.
emulate -R zsh
setopt err_exit pipe_fail

APP=6788226734
WORKFLOW=7FCED170-5143-4C0E-966B-DA4EAF997DF1
# External, Twitter
BETA_GROUPS=d4aa6b96-dc47-4a95-8e76-e045c4052928,74ea1e7d-f0e3-48a2-b4ed-39ab29740760
KEY_ID=5AU9UZ3558
ISSUER=69a6de7a-2dc8-47e3-e053-5b8c7c11a4d1
KEY_REF="op://ipw5r4bo3gxynv6fd6wmkfdxym/nry73trlnovglsc4ee5tcqo6qe/credential"
XCODE=${DEVELOPER_DIR:-$(ls -d /Applications/Xcode-27*.app/Contents/Developer 2>/dev/null | tail -1)}
[[ -d $XCODE ]] || XCODE=$(xcode-select -p)

say() { print -u2 "testflight: $*" }
die() { say "$*"; exit 1 }
json() { python3 -c "import json,sys; d=json.load(sys.stdin); $1" }

# Pick the run.
runs=$(asc xcode-cloud build-runs list --workflow-id $WORKFLOW --sort -number --limit 30)
if [[ -n ${1:-} ]]; then
  run=$(print -r -- $runs | json "print(next(r['id'] for r in d['data'] if str(r['attributes']['number']) == '$1'))") \
    || die "no Xcode Cloud run numbered $1 in the last 30"
  number=$1
else
  read run number <<<$(print -r -- $runs | json "r = next(r for r in d['data'] if r['attributes'].get('completionStatus') == 'FAILED'); print(r['id'], r['attributes']['number'])") \
    || die "no failed run in the last 30"
fi
existing=$(asc builds list --app $APP --build-number $number | json "print(len(d['data']))")
(( existing == 0 )) || die "build $number is already in App Store Connect"
say "shipping Xcode Cloud build $number ($run)"

work=$(mktemp -d "${TMPDIR:-/tmp}/testflight.XXXXXX")
trap 'rm -rf $work' EXIT
chmod 700 $work

# Download its archive.
action=$(asc xcode-cloud actions --run-id $run | json "print(next(a['id'] for a in d['data'] if 'Archive' in a['attributes']['name']))")
artifact=$(asc xcode-cloud artifacts list --action-id $action | json "print(next(a['id'] for a in d['data'] if a['attributes']['fileType'] == 'ARCHIVE'))") \
  || die "run $number has no archive (did the archive itself fail?)"
asc xcode-cloud artifacts download --id $artifact --path $work/archive.zip >/dev/null
unzip -q $work/archive.zip -d $work/unzipped
archive=($work/unzipped/**/*.xcarchive(N/))
(( $#archive )) || die "no .xcarchive in the artifact"
mv $archive[1] $work/build.xcarchive

# Xcode Cloud sets the build number at export, so the archive still has the
# project's; stamp the run's number into every bundle of ours.
for plist in $work/build.xcarchive/Products/**/Info.plist(N); do
  /usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' $plist 2>/dev/null | grep -q '^ai\.opencode\.' || continue
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $number" $plist
done
/usr/libexec/PlistBuddy -c "Set :ApplicationProperties:CFBundleVersion $number" $work/build.xcarchive/Info.plist

cat > $work/export.plist <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>upload</string>
  <key>signingStyle</key><string>automatic</string>
  <key>teamID</key><string>5NZ4Q7NXJ4</string>
</dict></plist>
EOF

# Sign and upload, then add to External and Twitter and submit for review; the key comes from 1Password.
say "signing and uploading $number with $(basename ${XCODE%/Contents/Developer})"
2password run --env "ASC_PRIVATE_KEY=$KEY_REF" -- zsh -c '
  set -e
  key='$work'/AuthKey.p8
  (umask 077; printf "%s\n" "$ASC_PRIVATE_KEY" > $key)
  DEVELOPER_DIR='$XCODE' xcodebuild -exportArchive -archivePath '$work'/build.xcarchive \
    -exportPath '$work'/out -exportOptionsPlist '$work'/export.plist -allowProvisioningUpdates \
    -authenticationKeyPath $key -authenticationKeyID '$KEY_ID' -authenticationKeyIssuerID '$ISSUER' \
    > '$work'/export.log 2>&1 || { rm -f $key; grep -E "error:" '$work'/export.log | sort -u >&2; exit 1; }
  rm -f $key
  print -u2 "testflight: uploaded; waiting for processing"
  export ASC_KEY_ID='$KEY_ID' ASC_ISSUER_ID='$ISSUER'
  asc builds wait --app '$APP' --build-number '$number' --fail-on-invalid --poll-interval 20s > '$work'/wait.json
  build=$(python3 -c "import json; print(json.load(open(\"'$work'/wait.json\"))[\"buildId\"])")
  asc builds add-groups --build-id $build --group '$BETA_GROUPS' --submit --confirm >/dev/null
  print -u2 "testflight: build '$number' is in the External and Twitter groups and submitted for beta review"
'
