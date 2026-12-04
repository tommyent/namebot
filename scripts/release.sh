#!/bin/zsh
# Builds Namebot from main. A release needs Developer ID, the notary profile, and the Sparkle key.
# --dry-run uses ad hoc signatures and a temporary Sparkle key. It sends nothing to Apple.
set -euo pipefail
umask 022
cd "$(dirname "$0")/.."

BUNDLE_ID=com.tommyent.namebot
SITE=https://tommyent.github.io/namebot
RELEASES=https://github.com/tommyent/namebot/releases
PROFILE="${NOTARY_PROFILE:-notary}"
PUBLIC_KEY_PLIST=Namebot-Info.plist
fail() { print -u2 -r -- "release: $1"; exit 1 }
plist() { plutil -extract "$1" raw "$2" }

case "$#:${1:-}" in
    0:) DRY=0 ;;
    1:--dry-run) DRY=1 ;;
    *) fail 'usage: scripts/release.sh [--dry-run]' ;;
esac

COMMIT="$(git rev-parse HEAD)"
if (( DRY )); then
    MODE=dry-run
    SIGN=(-s - --timestamp=none)
    IDENTITY='ad hoc'
else
    MODE=release
    [[ "$(git branch --show-current)" == main ]] || fail 'build a release on main'
    [[ -z "$(git status --porcelain --untracked-files=all)" ]] || fail 'commit the release inputs first'
    PUBLIC_KEY="$(plist SUPublicEDKey "$PUBLIC_KEY_PLIST")"
    [[ "$PUBLIC_KEY" =~ '^[A-Za-z0-9+/]{43}=$' ]] || fail "set the production SUPublicEDKey in $PUBLIC_KEY_PLIST"

    IDENTITY="${DEVELOPER_ID:-}"
    if [[ -z "$IDENTITY" ]]; then
        IDS=("${(@f)$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application: [^"]*\)"$/\1/p' | sort -u)}")
        (( ${#IDS} == 1 )) || fail 'expected one Developer ID Application identity, or set DEVELOPER_ID'
        IDENTITY="${IDS[1]}"
    fi
    [[ "$IDENTITY" == 'Developer ID Application: '*\(*\) ]] || fail 'DEVELOPER_ID must be the full Developer ID Application identity name'
    TEAM="${${IDENTITY##*\(}%\)}"
    SIGN=(-s "$IDENTITY" --timestamp)
fi

mkdir -p .build
DERIVED_DATA="$PWD/.build/xcode"
OUT="$(mktemp -d "$PWD/.build/$MODE.XXXXXX")"
APP="$OUT/Namebot.app"
print -r -- "$MODE: building $COMMIT into $OUT"
xcodebuild clean build -project Namebot.xcodeproj -scheme Namebot -configuration Release \
    -destination 'generic/platform=macOS' -derivedDataPath "$DERIVED_DATA" \
    -onlyUsePackageVersionsFromResolvedFile -skipPackageUpdates \
    CODE_SIGNING_ALLOWED=NO ARCHS=arm64 2>&1 | tee "$OUT/build.log" | xcbeautify -q \
    || fail "Xcode build failed. See $OUT/build.log"
ditto "$DERIVED_DATA/Build/Products/Release/Namebot.app" "$APP"
SPARKLE_BIN="$DERIVED_DATA/SourcePackages/artifacts/sparkle/Sparkle/bin"
PLIST="$APP/Contents/Info.plist"
EXE="$APP/Contents/MacOS/Namebot"
HELPER="$APP/Contents/Helpers/namebot-matcher"
VERSION="$(plist CFBundleShortVersionString "$PLIST")"
BUILD="$(plist CFBundleVersion "$PLIST")"
MINOS="$(plist LSMinimumSystemVersion "$PLIST")"
SDK="$(xcrun --sdk macosx --show-sdk-version)"
NOTES="docs/releases/$VERSION.md"
[[ "$VERSION" =~ '^[0-9]+(\.[0-9]+)+$' && -s "$NOTES" ]] || fail "expected release notes at $NOTES"
[[ "$(plist CFBundleIdentifier "$PLIST")" == "$BUNDLE_ID" ]] || fail 'unexpected bundle identifier'
[[ "$(plist SUFeedURL "$PLIST")" == "$SITE/appcast.xml" ]] || fail 'unexpected Sparkle feed URL'
[[ -x "$EXE" && -x "$HELPER" ]] || fail 'the Namebot executable or matcher is missing'
[[ -f "$APP/Contents/Frameworks/Sparkle.framework/Versions/B/Sparkle" ]] || fail 'Sparkle was not embedded'
for binary in "$EXE" "$HELPER"; do
    [[ "$(lipo -archs "$binary")" == arm64 ]] || fail "$binary must be arm64"
done
autoload -Uz is-at-least
HELPER_MINOS="$(vtool -show-build "$HELPER" | awk '$1 == "minos" { print $2 }')"
[[ -n "$HELPER_MINOS" ]] && is-at-least "$HELPER_MINOS" "$MINOS" || fail "the matcher must support macOS $MINOS"
vtool -show-build "$EXE" | awk -v minos="$MINOS" -v sdk="$SDK" '
    $1 == "minos" && $2 == minos { target++ }
    $1 == "sdk" && $2 == sdk { currentSDK++ }
    END { exit target != 1 || currentSDK != 1 }
' || fail "Namebot's Mach-O must match its macOS $MINOS target and SDK $SDK"

if (( DRY )); then
    # Sparkle can read the throwaway Ed25519 seed from stdin, so it never enters the Keychain or build output.
    PAIR="$(swift -e 'import CryptoKit; import Foundation; let key = Curve25519.Signing.PrivateKey(); print(key.rawRepresentation.base64EncodedString()); print(key.publicKey.rawRepresentation.base64EncodedString())')"
    KEY="${PAIR%%$'\n'*}"
    plutil -replace SUPublicEDKey -string "${PAIR##*$'\n'}" "$PLIST"
    APPCAST_KEY=(--ed-key-file -)
else
    [[ "$(git rev-parse HEAD)" == "$COMMIT" && -z "$(git status --porcelain --untracked-files=all)" ]] \
        || fail 'the checkout changed during the build'
    KEY=''
    APPCAST_KEY=(--account "$BUNDLE_ID")
    [[ "$("$SPARKLE_BIN/generate_keys" "${APPCAST_KEY[@]}" -p)" == "$PUBLIC_KEY" && "$(plist SUPublicEDKey "$PLIST")" == "$PUBLIC_KEY" ]] \
        || fail "SUPublicEDKey does not match the Keychain key for $BUNDLE_ID"
    xcrun notarytool history --keychain-profile "$PROFILE" > "$OUT/notary-history.log" 2>&1 \
        || fail "notarytool could not use profile $PROFILE. See $OUT/notary-history.log"
fi

# Sign code from the inside out and keep Sparkle's component entitlements.
for code in "$APP"/Contents/**/*(NDod); do
    [[ -h "$code" || "$code" == "$EXE" ]] && continue
    if [[ -d "$code" && "$code" == *.(framework|app|appex|xpc) ]] || [[ -f "$code" && "$(file -b "$code")" == Mach-O* ]]; then
        codesign -f "${SIGN[@]}" --options runtime --preserve-metadata=entitlements "$code"
    fi
done
codesign -f "${SIGN[@]}" --options runtime "$APP"
chmod -R a+rX "$APP"
codesign --verify --deep --strict --all-architectures "$APP"
for code in "$APP"/Contents/**/*(.ND); do
    [[ "$(file -b "$code")" == Mach-O* ]] || continue
    ARCHITECTURES="$(lipo -archs "$code")"
    for arch in ${=ARCHITECTURES}; do
        INFO="$(codesign -dvv --arch "$arch" "$code" 2>&1)"
        [[ "$(print -r -- "$INFO" | grep '^CodeDirectory')" == *runtime* ]] || fail "$code ($arch) lacks the hardened runtime"
        if (( DRY )); then
            [[ "$INFO" == *Signature=adhoc* ]] || fail "$code ($arch) was not signed locally"
        else
            [[ "$INFO" == *"Authority=$IDENTITY"* && "$INFO" == *"TeamIdentifier=$TEAM"* && "$INFO" == *Timestamp=* ]] \
                || fail "$code ($arch) lacks this Developer ID or a secure timestamp"
        fi
    done
    [[ "$(codesign -d --entitlements - --xml "$code" 2>/dev/null)" != *get-task-allow* ]] || fail "$code allows debugger attachment"
    print -r -- "checked ${code#"$APP"/} ($ARCHITECTURES)"
done
[[ "$(codesign -d --entitlements - --xml "$APP" 2>/dev/null)" != *disable-library-validation* ]] \
    || fail 'Namebot disables library validation'

NOTARY=()
notarize() {
    local name="${1:t}" id verdict
    xcrun notarytool submit "$1" --keychain-profile "$PROFILE" --wait --output-format json > "$OUT/$name.notary.json" || true
    id="$(plist id "$OUT/$name.notary.json")" || fail "no submission ID. See $OUT/$name.notary.json"
    verdict="$(plist status "$OUT/$name.notary.json")"
    xcrun notarytool log "$id" --keychain-profile "$PROFILE" "$OUT/$name.notary-log.json" || true
    [[ "$verdict" == Accepted ]] || fail "notarization of $name: $verdict. See $OUT/$name.notary-log.json"
    print -r -- "notarization of $name: $verdict ($id)"
    NOTARY+=("$name $id")
}
gatekeeper() {
    local verdict
    verdict="$(spctl --assess -vvv "$@" 2>&1)" || fail "Gatekeeper rejected: $verdict"
    [[ "$verdict" == *'source=Notarized Developer ID'* ]] || fail "Gatekeeper did not recognize notarization: $verdict"
    print -r -- "$verdict"
}

if (( ! DRY )); then
    ditto -c -k --keepParent "$APP" "$OUT/Namebot.zip"
    notarize "$OUT/Namebot.zip"
    xcrun stapler staple "$APP"
    xcrun stapler validate "$APP"
    gatekeeper --type execute "$APP"
fi
[[ -z "$(find "$APP" ! -type l ! -perm -o+r)" ]] || fail 'the app contains files unreadable by other accounts'

DMG="$OUT/Namebot-$VERSION.dmg"
mkdir "$OUT/dmg"
ditto "$APP" "$OUT/dmg/Namebot.app"
ln -s /Applications "$OUT/dmg/Applications"
# shortcut: hdiutil's create flags are deprecated on newer macOS. Switch when diskutil image create is needed.
hdiutil create -volname "Namebot $VERSION" -srcfolder "$OUT/dmg" -format UDZO -o "$DMG"
codesign "${SIGN[@]}" "$DMG"
codesign --verify "$DMG"
if (( ! DRY )); then
    notarize "$DMG"
    xcrun stapler staple "$DMG"
    xcrun stapler validate "$DMG"
    gatekeeper --type open --context context:primary-signature "$DMG"
fi
cp "$DMG" "$OUT/Namebot.dmg"
cmp "$DMG" "$OUT/Namebot.dmg" || fail 'the DMG copies differ'

UPDATES="$OUT/updates"
mkdir "$UPDATES"
ln "$DMG" "$UPDATES/${DMG:t}"
cp "$NOTES" "$UPDATES/Namebot-$VERSION.md"
DOWNLOAD="$RELEASES/download/v$VERSION"
"$SPARKLE_BIN/generate_appcast" "${APPCAST_KEY[@]}" --maximum-deltas 0 --embed-release-notes \
    --download-url-prefix "$DOWNLOAD/" --full-release-notes-url "$RELEASES" --link "$SITE/" "$UPDATES" <<< "$KEY"
APPCAST="$UPDATES/appcast.xml"
item() { xmllint --xpath "string(/rss/channel/item$1)" "$APPCAST"; }
[[ "$(xmllint --xpath 'count(/rss/channel/item)' "$APPCAST")" == 1 \
    && "$(item "/*[local-name()='version']")" == "$BUILD" \
    && "$(item "/*[local-name()='shortVersionString']")" == "$VERSION" \
    && "$(item "/*[local-name()='minimumSystemVersion']")" == "$MINOS" \
    && "$(item "/*[local-name()='hardwareRequirements']")" == arm64 \
    && "$(item '/enclosure/@url')" == "$DOWNLOAD/${DMG:t}" \
    && "$(item '/enclosure/@length')" == "$(stat -f %z "$DMG")" \
    && "$(item "/description/@*[local-name()='format']")" == markdown \
    && "$(item '/description')" == "$(<"$NOTES")" ]] || fail "invalid appcast item in $APPCAST"
SIGNATURE="$(item "/enclosure/@*[local-name()='edSignature']")"
[[ -n "$SIGNATURE" ]] || fail 'appcast has no EdDSA signature'
"$SPARKLE_BIN/sign_update" "${APPCAST_KEY[@]}" --verify "$DMG" "$SIGNATURE" <<< "$KEY"
print -r -- "checked Sparkle appcast: $APPCAST"

(
    cd "$OUT"
    shasum -a 256 "${DMG:t}" Namebot.dmg > SHA256SUMS
)
{
    print -r -- "mode: $MODE"
    print -r -- "version: $VERSION ($BUILD)"
    print -r -- "commit: $COMMIT"
    print -r -- "minimum macOS: $MINOS, SDK $SDK, Apple silicon"
    print -r -- "identity: $IDENTITY"
    print -r -- "notary: ${(j:, :)NOTARY}"
    print -r -- 'assets: SHA256SUMS'
    print -r -- 'appcast: updates/appcast.xml'
} > "$OUT/manifest.txt"
cat "$OUT/manifest.txt"
if (( DRY )); then
    print -r -- "dry run: $APP is signed and checked; nothing was sent to Apple"
else
    print -r -- "Verified release: $DMG"
fi
