#!/usr/bin/env bash
set -euo pipefail

if [[ "${1:-}" == "--help" ]]; then
  cat <<'HELP'
Usage: script/package_release.sh
Required environment:
  GITPICO_SIGNING_IDENTITY       Developer ID Application identity
  GITPICO_TEAM_ID                Apple Developer team identifier
  GITPICO_NOTARY_PROFILE         Existing notarytool Keychain profile, or set GITPICO_ASC_PROFILE
  GITPICO_ASC_PROFILE            Existing asc authentication profile (alternative to notarytool)
  GITPICO_UPDATE_FEED_URL        Optional HTTPS appcast URL (defaults to GitHub Releases)
  GITPICO_UPDATE_PUBLIC_KEY      Base64 Ed25519 key (defaults to Configuration/SparklePublicKey.txt)
  GITPICO_UPDATE_DOWNLOAD_PREFIX Optional HTTPS download directory (defaults to this build's GitHub Release)
Optional:
  GITPICO_SPARKLE_BIN            Sparkle tools directory
  GITPICO_SPARKLE_ACCOUNT        Keychain Ed25519 account (default com.willsuo.GitPico.updates)
  GITPICO_SENTRY_ORG             Sentry organization slug for dSYM upload (defaults to Distribution.json)
  GITPICO_SENTRY_PROJECT         Sentry project slug for dSYM upload (defaults to Distribution.json)
  GITPICO_SKIP_SENTRY_DSYM       Set to 1 to skip uploading dSYMs to Sentry
Builds a universal app, notarizes/staples it and prepares a signed appcast.
Does not upload, publish or alter the development marketing version.
HELP
  exit 0
fi

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"
publisher_setting() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get(sys.argv[2], ""))' "$ROOT_DIR/Configuration/Distribution.json" "$1"; }
GITPICO_SIGNING_IDENTITY="${GITPICO_SIGNING_IDENTITY:-$(publisher_setting signingIdentity)}"
GITPICO_TEAM_ID="${GITPICO_TEAM_ID:-$(publisher_setting teamID)}"
GITPICO_SENTRY_ORG="${GITPICO_SENTRY_ORG:-$(publisher_setting sentryOrganization)}"
GITPICO_SENTRY_PROJECT="${GITPICO_SENTRY_PROJECT:-$(publisher_setting sentryProject)}"
if [[ -z "${GITPICO_NOTARY_PROFILE:-}" && -z "${GITPICO_ASC_PROFILE:-}" ]]; then GITPICO_ASC_PROFILE="$(publisher_setting ascProfile)"; fi
[[ -n "$GITPICO_SIGNING_IDENTITY" && -n "$GITPICO_TEAM_ID" ]] || { echo 'Configure the publisher signing identity and team.' >&2; exit 1; }
[[ -n "${GITPICO_NOTARY_PROFILE:-}" || -n "${GITPICO_ASC_PROFILE:-}" ]] || { echo 'Set GITPICO_NOTARY_PROFILE or GITPICO_ASC_PROFILE.' >&2; exit 1; }
GITPICO_UPDATE_FEED_URL="${GITPICO_UPDATE_FEED_URL:-https://github.com/WillSuo-Github/GitPico/releases/latest/download/appcast.xml}"
export GITPICO_UPDATE_FEED_URL
[[ "$GITPICO_SIGNING_IDENTITY" == "Developer ID Application:"* ]] || { echo 'A Developer ID Application signing identity is required.' >&2; exit 1; }
GITPICO_UPDATE_PUBLIC_KEY="${GITPICO_UPDATE_PUBLIC_KEY:-$(cat "$ROOT_DIR/Configuration/SparklePublicKey.txt")}"
export GITPICO_UPDATE_PUBLIC_KEY
[[ -z "$(git status --porcelain)" ]] || { echo 'Commit reviewed source changes before packaging a release.' >&2; exit 1; }
SOURCE_COMMIT="$(git rev-parse HEAD)"
verify_source() {
  [[ "$(git rev-parse HEAD)" == "$SOURCE_COMMIT" && -z "$(git status --porcelain)" ]] || { echo 'Source changed during packaging. Keep the logs and rebuild from one clean commit.' >&2; exit 1; }
}
python3 - <<'PY'
import base64, os
from urllib.parse import urlsplit
for name in ('GITPICO_UPDATE_FEED_URL', 'GITPICO_UPDATE_DOWNLOAD_PREFIX'):
    if not os.environ.get(name): continue
    value = urlsplit(os.environ[name])
    if value.scheme != 'https' or not value.hostname or value.username or value.password or value.fragment or value.query:
        raise SystemExit(name + ' must use HTTPS without credentials, queries or fragments.')
if len(base64.b64decode(os.environ['GITPICO_UPDATE_PUBLIC_KEY'], validate=True)) != 32:
    raise SystemExit('The update public key must decode to 32 bytes.')
PY

ARCHIVE_DIR="$ROOT_DIR/.build/distribution/$(TZ=Asia/Shanghai date +%Y%m%d%H%M%S)"
mkdir -p "$ARCHIVE_DIR"
xcodebuild archive -project GitPico.xcodeproj -scheme GitPico -configuration Release \
  -destination 'generic/platform=macOS' -archivePath "$ARCHIVE_DIR/GitPico.xcarchive" \
  -derivedDataPath "$ROOT_DIR/.build/distribution-derived" \
  ARCHS='arm64 x86_64' ONLY_ACTIVE_ARCH=NO ENABLE_HARDENED_RUNTIME=YES \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$GITPICO_SIGNING_IDENTITY" DEVELOPMENT_TEAM="$GITPICO_TEAM_ID" \
  GITPICO_UPDATE_FEED_URL="$GITPICO_UPDATE_FEED_URL" GITPICO_UPDATE_PUBLIC_KEY="$GITPICO_UPDATE_PUBLIC_KEY" \
  > "$ARCHIVE_DIR/archive.log" 2>&1
python3 - "$ARCHIVE_DIR/ExportOptions.plist" "$GITPICO_TEAM_ID" "$GITPICO_SIGNING_IDENTITY" <<'PY'
import plistlib, sys
with open(sys.argv[1], 'wb') as stream:
    plistlib.dump({'method': 'developer-id', 'teamID': sys.argv[2], 'signingStyle': 'manual',
                  'signingCertificate': sys.argv[3], 'manageAppVersionAndBuildNumber': False,
                  'stripSwiftSymbols': True}, stream)
PY
xcodebuild -exportArchive -archivePath "$ARCHIVE_DIR/GitPico.xcarchive" \
  -exportPath "$ARCHIVE_DIR/export" -exportOptionsPlist "$ARCHIVE_DIR/ExportOptions.plist" \
  > "$ARCHIVE_DIR/export.log" 2>&1
APP="$ARCHIVE_DIR/export/GitPico.app"
verify_source
BUILD_ID="$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$APP/Contents/Info.plist")"
OUTPUT_DIR="$ROOT_DIR/dist/releases/$BUILD_ID"
GITPICO_UPDATE_DOWNLOAD_PREFIX="${GITPICO_UPDATE_DOWNLOAD_PREFIX:-https://github.com/WillSuo-Github/GitPico/releases/download/build-$BUILD_ID}"
mkdir -p "$OUTPUT_DIR"
codesign --verify --deep --strict "$APP"
for architecture in arm64 x86_64; do lipo "$APP/Contents/MacOS/GitPico" -verify_arch "$architecture"; done
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ARCHIVE_DIR/notarization.zip"
if [[ -n "${GITPICO_ASC_PROFILE:-}" ]]; then
  asc --profile "$GITPICO_ASC_PROFILE" notarization submit --file "$ARCHIVE_DIR/notarization.zip" --wait --output json > "$OUTPUT_DIR/notarization-provider.json"
else
  xcrun notarytool submit "$ARCHIVE_DIR/notarization.zip" --keychain-profile "$GITPICO_NOTARY_PROFILE" --wait --output-format json > "$OUTPUT_DIR/notarization-provider.json"
fi
python3 "$ROOT_DIR/script/normalize_notarization.py" "$OUTPUT_DIR/notarization-provider.json" "$OUTPUT_DIR/notarization.json"
xcrun stapler staple "$APP"
xcrun stapler validate "$APP"
spctl --assess --type execute "$APP"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$OUTPUT_DIR/GitPico-$BUILD_ID.zip"
SPARKLE_BIN="${GITPICO_SPARKLE_BIN:-$ROOT_DIR/.build/distribution-derived/SourcePackages/artifacts/sparkle/Sparkle/bin}"
"$SPARKLE_BIN/generate_appcast" --account "${GITPICO_SPARKLE_ACCOUNT:-com.willsuo.GitPico.updates}" \
  --download-url-prefix "${GITPICO_UPDATE_DOWNLOAD_PREFIX%/}/" "$OUTPUT_DIR"
python3 "$ROOT_DIR/script/validate_appcast.py" "$OUTPUT_DIR/appcast.xml" "$BUILD_ID"
if [[ "${GITPICO_SKIP_SENTRY_DSYM:-0}" != "1" && -n "$GITPICO_SENTRY_ORG" && -n "$GITPICO_SENTRY_PROJECT" && -d "$ARCHIVE_DIR/GitPico.xcarchive/dSYMs" ]] && command -v sentry-cli >/dev/null 2>&1; then
  if [[ -n "${SENTRY_AUTH_TOKEN:-}" || -f "$HOME/.sentryclirc" ]]; then
    sentry-cli debug-files upload --org "$GITPICO_SENTRY_ORG" --project "$GITPICO_SENTRY_PROJECT" \
      "$ARCHIVE_DIR/GitPico.xcarchive/dSYMs" > "$OUTPUT_DIR/sentry-dsym.log" 2>&1
  fi
fi
verify_source
python3 - "$OUTPUT_DIR" "$BUILD_ID" "$SOURCE_COMMIT" <<'PY'
import hashlib, json, sys
from pathlib import Path
folder, build, commit = Path(sys.argv[1]), sys.argv[2], sys.argv[3]
archive = folder / ('GitPico-' + build + '.zip')
def hash_archive(path):
    digest = hashlib.sha256()
    with path.open('rb') as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b''): digest.update(chunk)
    return digest.hexdigest()
(folder / 'manifest.json').write_text(json.dumps({'build': build, 'commit': commit, 'sha256': hash_archive(archive)}, indent=2) + '\n')
PY
echo "Prepared signed, notarized release and appcast in $OUTPUT_DIR. Nothing was uploaded."
