#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

for arg in "$@"; do
    case "$arg" in
        VERSION=*|BUILD=*|RELEASE_CHANNEL=*|ARCH=*|RELEASE_LABEL=*|DRY_RUN=*|SIGN_IDENTITY=*|ENABLE_HARDENED_RUNTIME=*|NOTARIZE=*|NOTARY_PROFILE=*|BUILD_DIR=*|ENTITLEMENT_PUBLIC_KEYS_FILE=*)
            export "$arg"
            ;;
        *)
            echo "error: unsupported argument '$arg'; use KEY=value overrides" >&2
            exit 1
            ;;
    esac
done

source "$ROOT_DIR/Scripts/app-bundle.sh"
source_plist_value() {
    /usr/libexec/PlistBuddy -c "Print :$1" "$2"
}

VERSION="${VERSION:-$(source_plist_value CFBundleShortVersionString "$ROOT_DIR/Sources/GlassEQApp/Info.plist")}"
BUILD="${BUILD:-$(source_plist_value CFBundleVersion "$ROOT_DIR/Sources/GlassEQApp/Info.plist")}"
RELEASE_CHANNEL="${RELEASE_CHANNEL:-beta}"
ARCH="${ARCH:-arm64}"
RELEASE_LABEL="${RELEASE_LABEL:-}"
DRY_RUN="${DRY_RUN:-0}"
SIGN_IDENTITY="${SIGN_IDENTITY:-}"
ENABLE_HARDENED_RUNTIME="${ENABLE_HARDENED_RUNTIME:-0}"
NOTARIZE="${NOTARIZE:-0}"
NOTARY_PROFILE="${NOTARY_PROFILE:-}"
BUILD_DIR="${BUILD_DIR:-$ROOT_DIR/.build/release-app}"
# A JSON object of key identifier to base64 Ed25519 public key. Production builds must embed one
# so the app enforces licensing; a build without the dictionary runs unrestricted by design.
ENTITLEMENT_PUBLIC_KEYS_FILE="${ENTITLEMENT_PUBLIC_KEYS_FILE:-}"
ENTITLEMENT_PUBLIC_KEYS_INFO_KEY="GlassEQEntitlementPublicKeys"
MIGRATION_PLIST="$ROOT_DIR/Sources/GlassEQApp/Resources/container-migration.plist"
TRADEMARKS_FILE="$ROOT_DIR/TRADEMARKS.md"
SOURCE_REPOSITORY_URL="https://github.com/juhokoskela/GlassEQ"

verify_signed_entitlements() {
    local bundle_path="$1"
    shift
    codesign -d --entitlements :- "$bundle_path" 2>/dev/null |
        plutil -convert json -o - - |
        /usr/bin/python3 -c 'import json, sys
actual = json.load(sys.stdin)
sys.exit(0 if set(actual) == set(sys.argv[1:]) and all(v is True for v in actual.values()) else 1)' "$@" ||
        fail "signed bundle '$bundle_path' has unexpected entitlements"
}

is_dry_run() {
    [[ "$DRY_RUN" == "1" || "$DRY_RUN" == "true" || "$DRY_RUN" == "yes" ]]
}

default_release_label() {
    if [[ "$VERSION" =~ ^([0-9]+)\.([0-9]+)\.0$ ]]; then
        echo "${RELEASE_CHANNEL}-${BASH_REMATCH[1]}.${BASH_REMATCH[2]}"
    else
        echo "${RELEASE_CHANNEL}-${VERSION}"
    fi
}

normalize_path() {
    /usr/bin/python3 -c 'import pathlib, sys; print(pathlib.Path(sys.argv[1]).expanduser().resolve(strict=False))' "$1"
}

normalize_build_dir() {
    local input="$1"
    local normalized
    local build_root
    normalized="$(normalize_path "$input")"
    build_root="$(normalize_path "$ROOT_DIR/.build")"

    if [[ "$normalized" != "$build_root" && "$normalized" != "$build_root"/* ]]; then
        fail "BUILD_DIR must resolve under '$build_root'; got '$normalized'"
    fi

    echo "$normalized"
}

validate_inputs() {
    [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "VERSION must match MAJOR.MINOR.PATCH; got '$VERSION'"
    [[ "$BUILD" =~ ^[1-9][0-9]*(\.(0|[1-9][0-9]*)){0,2}$ ]] || fail "BUILD must be a positive integer or dotted numeric build; got '$BUILD'"
    [[ "$RELEASE_LABEL" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]] || fail "RELEASE_LABEL must be 1-64 URL-safe label characters and start with a letter or number; got '$RELEASE_LABEL'"

    case "$ARCH" in
        arm64|x86_64) ;;
        *) fail "ARCH must be arm64 or x86_64; got '$ARCH'" ;;
    esac

    case "$RELEASE_CHANNEL" in
        alpha|beta|production) ;;
        *) fail "RELEASE_CHANNEL must be alpha, beta, or production; got '$RELEASE_CHANNEL'" ;;
    esac

    if [[ "$RELEASE_CHANNEL" != "production" ]]; then
        [[ "$ARCH" == "arm64" ]] || fail "$RELEASE_CHANNEL builds are arm64-only"
        [[ -z "$SIGN_IDENTITY" || "$SIGN_IDENTITY" == "-" ]] || fail "$RELEASE_CHANNEL builds must use ad hoc signing; unset SIGN_IDENTITY or set it to '-'"
        [[ "$ENABLE_HARDENED_RUNTIME" == "0" || "$ENABLE_HARDENED_RUNTIME" == "false" ]] || fail "$RELEASE_CHANNEL builds do not enable Hardened Runtime"
        [[ "$NOTARIZE" == "0" || "$NOTARIZE" == "false" ]] || fail "$RELEASE_CHANNEL builds are not notarized"
        [[ -z "$NOTARY_PROFILE" ]] || fail "$RELEASE_CHANNEL builds must not set NOTARY_PROFILE"
        SIGN_IDENTITY="-"
        return
    fi

    [[ -n "$SIGN_IDENTITY" && "$SIGN_IDENTITY" != "-" ]] || fail "production builds require SIGN_IDENTITY='Developer ID Application: ...'"
    [[ "$SIGN_IDENTITY" == Developer\ ID\ Application:* ]] || fail "production SIGN_IDENTITY must be a Developer ID Application identity"
    [[ "$ENABLE_HARDENED_RUNTIME" == "1" || "$ENABLE_HARDENED_RUNTIME" == "true" ]] || fail "production builds require ENABLE_HARDENED_RUNTIME=1"
    [[ "$NOTARIZE" == "1" || "$NOTARIZE" == "true" ]] || fail "production builds require NOTARIZE=1"
    [[ -n "$NOTARY_PROFILE" ]] || fail "production notarization requires NOTARY_PROFILE"
    [[ -n "$ENTITLEMENT_PUBLIC_KEYS_FILE" ]] ||
        fail "production builds require ENTITLEMENT_PUBLIC_KEYS_FILE so the app enforces licensing"
}

derive_paths() {
    DIST_DIR="$1"
    derive_app_paths
    PACKAGE_DIR="$BUILD_DIR/package"
    PACKAGE_APP_DIR="$PACKAGE_DIR/$APP_NAME.app"
    SOURCE_ARCHIVE_NAME="$APP_NAME-$RELEASE_LABEL-source.tar.gz"
    SOURCE_ARCHIVE_PATH="$PACKAGE_DIR/$SOURCE_ARCHIVE_NAME"
    SOURCE_NOTICE_PATH="$PACKAGE_DIR/SOURCE.md"
    ZIP_PATH="$DIST_DIR/$APP_NAME-$RELEASE_LABEL-macos26-$ARCH.zip"
    CHECKSUM_PATH="$ZIP_PATH.sha256"
    DSYM_DIR="$BUILD_DIR/dSYMs"
    DSYM_ZIP_PATH="$DIST_DIR/$APP_NAME-$RELEASE_LABEL-macos26-$ARCH-dSYMs.zip"
    DMG_PATH="$DIST_DIR/$APP_NAME-$RELEASE_LABEL-macos26-$ARCH.dmg"
    EVIDENCE_PATH="$DIST_DIR/$APP_NAME-$RELEASE_LABEL-macos26-$ARCH-release-evidence.md"
}

capture_source_revision() {
    local source_status

    [[ -f "$LICENSE_FILE" ]] || fail "release checkout is missing LICENSE"
    [[ -f "$TRADEMARKS_FILE" ]] || fail "release checkout is missing TRADEMARKS.md"
    git rev-parse --is-inside-work-tree >/dev/null 2>&1 || fail "release builds require a Git checkout"
    [[ ! -f "$ROOT_DIR/.gitmodules" ]] || fail "release source packaging does not yet support Git submodules"

    source_status="$(git status --porcelain=v1 --untracked-files=all)"
    [[ -z "$source_status" ]] || fail "release builds require a clean checkout so the Corresponding Source matches the binary"

    SOURCE_REVISION="$(git rev-parse --verify HEAD)"
}

verify_source_revision_unchanged() {
    local current_revision
    local source_status

    current_revision="$(git rev-parse --verify HEAD)"
    [[ "$current_revision" == "$SOURCE_REVISION" ]] || fail "Git HEAD changed during the release build"

    source_status="$(git status --porcelain=v1 --untracked-files=all)"
    [[ -z "$source_status" ]] || fail "the checkout changed during the release build"
}

create_source_archive() {
    local source_root="$APP_NAME-$RELEASE_LABEL-source"

    git archive \
        --format=tar.gz \
        --prefix="$source_root/" \
        --output="$SOURCE_ARCHIVE_PATH" \
        "$SOURCE_REVISION"

    local entry listing
    listing="$(tar -tzf "$SOURCE_ARCHIVE_PATH")"
    for entry in Package.swift Scripts/build-release-app.sh Scripts/app-bundle.sh; do
        grep -Fx "$source_root/$entry" <<< "$listing" >/dev/null || fail "Corresponding Source archive is missing $entry"
    done
    tar -xOzf "$SOURCE_ARCHIVE_PATH" "$source_root/LICENSE" | cmp -s - "$LICENSE_FILE" ||
        fail "Corresponding Source archive does not contain the release license"

    cat > "$SOURCE_NOTICE_PATH" <<EOF
# GlassEQ Corresponding Source

This distribution was built from Git commit \`$SOURCE_REVISION\`.

The complete machine-readable Corresponding Source is included as \`$SOURCE_ARCHIVE_NAME\`.

Official repository: $SOURCE_REPOSITORY_URL

Build inputs: version $VERSION, build $BUILD, channel $RELEASE_CHANNEL, architecture $ARCH, release label $RELEASE_LABEL.

GlassEQ is licensed under GPL-3.0-or-later. See \`LICENSE\` for the full license.

The GlassEQ name and logo are trademarks of Juho Koskela. See \`TRADEMARKS.md\` for the policy that applies to redistributed and modified builds.
EOF
}

notarize() (
    local artifact="$1" output id status
    output="$(xcrun notarytool submit "$artifact" --keychain-profile "$NOTARY_PROFILE" --output-format json)" ||
        fail "notarization submission failed for $(basename "$artifact")"
    id="$(plutil -extract id raw -o - - <<< "$output")" || fail "notarization submission ID missing"
    echo "Notarization submission for $(basename "$artifact"): $id" >&2
    output="$(xcrun notarytool wait "$id" --keychain-profile "$NOTARY_PROFILE" --output-format json)" ||
        fail "notarization wait failed for submission $id: $output"
    status="$(plutil -extract status raw -o - - <<< "$output")" || fail "notarization status missing for $id"
    [[ "$status" == "Accepted" ]] || fail "notarization ended with status '$status' (submission $id)"
    echo "$id"
)

write_checksum() (
    cd "$DIST_DIR"
    local name
    name="$(basename "$1")"
    shasum -a 256 "$name" > "$name.sha256"
)

verify_disk_image() {
    hdiutil verify -quiet "$DMG_PATH" || fail "disk image failed its integrity check"
    DMG_MOUNT_DIR="$(mktemp -d "$BUILD_DIR/mount.XXXXXXXX")"
    local mounted_app="$DMG_MOUNT_DIR/$APP_NAME.app"
    trap 'hdiutil detach -quiet "$DMG_MOUNT_DIR" 2>/dev/null || hdiutil detach -force -quiet "$DMG_MOUNT_DIR" 2>/dev/null || true; rmdir "$DMG_MOUNT_DIR"; cleanup_stage' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    hdiutil attach -readonly -nobrowse -noautoopen -quiet -mountpoint "$DMG_MOUNT_DIR" "$DMG_PATH" &
    local attach_pid=$!
    trap 'kill "$attach_pid" 2>/dev/null || true; wait "$attach_pid" || true; exit 130' INT
    trap 'kill "$attach_pid" 2>/dev/null || true; wait "$attach_pid" || true; exit 143' TERM
    wait "$attach_pid"
    trap 'exit 130' INT
    trap 'exit 143' TERM
    [[ -d "$mounted_app" ]] || fail "disk image is missing $APP_NAME.app"
    [[ "$(readlink "$DMG_MOUNT_DIR/Applications")" == /Applications ]] || fail "disk image is missing the Applications link"
    cmp -s "$DMG_MOUNT_DIR/LICENSE" "$LICENSE_FILE" || fail "disk image contains the wrong license"
    [[ -f "$DMG_MOUNT_DIR/TRADEMARKS.md" ]] || fail "disk image is missing TRADEMARKS.md"
    [[ -f "$DMG_MOUNT_DIR/SOURCE.md" ]] || fail "disk image is missing SOURCE.md"
    [[ -f "$DMG_MOUNT_DIR/$SOURCE_ARCHIVE_NAME" ]] || fail "disk image is missing Corresponding Source"
    verify_app_signatures "$mounted_app"
    if [[ -n "$ENTITLEMENT_PUBLIC_KEYS_FILE" ]]; then
        /usr/bin/python3 - "$mounted_app/Contents/Info.plist" "$ENTITLEMENT_PUBLIC_KEYS_JSON" <<'PYTHON'
import json, plistlib, sys
with open(sys.argv[1], "rb") as plist:
    if plistlib.load(plist).get("GlassEQEntitlementPublicKeys") != json.loads(sys.argv[2]):
        sys.exit("The disk image contains the wrong entitlement verification keys")
PYTHON
    fi
    if [[ "$RELEASE_CHANNEL" == "production" ]]; then
        xcrun stapler validate "$mounted_app" >/dev/null || fail "the app inside the disk image is not stapled"
    fi
    hdiutil detach -quiet "$DMG_MOUNT_DIR" || hdiutil detach -force -quiet "$DMG_MOUNT_DIR"
    rmdir "$DMG_MOUNT_DIR"
    trap cleanup_stage EXIT
}

write_release_evidence() {
    cat > "$EVIDENCE_PATH" <<EOF
# GlassEQ release evidence

- Release label: $RELEASE_LABEL
- Version: $VERSION ($BUILD)
- Channel: $RELEASE_CHANNEL
- Architecture: $ARCH
- Source revision: $SOURCE_REVISION
- Built: $(date -u +%Y-%m-%dT%H:%M:%SZ)
- Signing identity: $([[ "$SIGN_IDENTITY" == "-" ]] && echo "ad hoc" || echo "$SIGN_IDENTITY")
- Hardened Runtime: $ENABLE_HARDENED_RUNTIME
- App notarization submission: $APP_NOTARIZATION_ID
- Disk image notarization submission: $DMG_NOTARIZATION_ID
- Licensing: $(licensing_summary)
- Xcode: $(xcodebuild -version 2>/dev/null | tr '\n' ' ' | sed 's/ *$//')
- Swift: $(swift --version 2>&1 | head -n 1)
- $APP_NAME UUID: $(dwarfdump --uuid "$MACOS_DIR/$APP_NAME" | awk '{print $2}')
- $SETTINGS_APP_NAME UUID: $(dwarfdump --uuid "$SETTINGS_MACOS_DIR/$SETTINGS_APP_NAME" | awk '{print $2}')

## Artifacts (SHA-256)

- $(basename "$ZIP_PATH"): $(awk '{print $1}' "${ZIP_PATH}.sha256")
- $(basename "$DMG_PATH"): $(awk '{print $1}' "${DMG_PATH}.sha256")
- $(basename "$DSYM_ZIP_PATH"): $(awk '{print $1}' "${DSYM_ZIP_PATH}.sha256")
EOF
}

verify_release_archive() {
    local source_root="$APP_NAME-$RELEASE_LABEL-source"

    unzip -tq "$ZIP_PATH" >/dev/null || fail "release archive failed its integrity check"
    local entry listing
    listing="$(unzip -Z1 "$ZIP_PATH")"
    for entry in "$APP_NAME.app/" LICENSE SOURCE.md TRADEMARKS.md "$SOURCE_ARCHIVE_NAME"; do
        grep -Fx "$entry" <<< "$listing" >/dev/null || fail "release archive is missing $entry"
    done
    unzip -p "$ZIP_PATH" LICENSE | cmp -s - "$LICENSE_FILE" || fail "release archive contains the wrong license"
    unzip -p "$ZIP_PATH" "$APP_NAME.app/Contents/Resources/LICENSE" | cmp -s - "$LICENSE_FILE" ||
        fail "the packaged app contains the wrong license"
    unzip -p "$ZIP_PATH" "$SOURCE_ARCHIVE_NAME" |
        tar -xOzf - "$source_root/LICENSE" |
        cmp -s - "$LICENSE_FILE" || fail "packaged Corresponding Source contains the wrong license"
}

# Applies stricter release validation to the keys file: a non-empty JSON object whose
# values are canonical base64 of 32-byte Ed25519 public keys, and whose identifiers have no
# whitespace. Keep the validated JSON in memory so embedding cannot reread a changed source file.
ENTITLEMENT_PUBLIC_KEYS_JSON=""
validate_entitlement_public_keys_file() {
    local file="$1"
    [[ -f "$file" ]] || fail "ENTITLEMENT_PUBLIC_KEYS_FILE '$file' does not exist"
    ENTITLEMENT_PUBLIC_KEYS_JSON="$(/usr/bin/python3 - "$file" <<'PYTHON'
import base64, json, sys

def unique_keys(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError("duplicate key identifier")
    return result

source = sys.argv[1]
try:
    with open(source, "rb") as handle:
        keys = json.load(handle, object_pairs_hook=unique_keys)
except Exception as error:
    sys.exit(f"error: ENTITLEMENT_PUBLIC_KEYS_FILE is not valid JSON: {error}")
if not isinstance(keys, dict) or not keys:
    sys.exit("error: ENTITLEMENT_PUBLIC_KEYS_FILE must be a non-empty JSON object of key identifier to public key")
for identifier, encoded in keys.items():
    if not identifier or any(character.isspace() for character in identifier):
        sys.exit(f"error: key identifier {identifier!r} must be non-empty without whitespace")
    if not isinstance(encoded, str):
        sys.exit(f"error: key {identifier!r} must be a base64 string")
    try:
        raw = base64.b64decode(encoded, validate=True)
    except Exception:
        sys.exit(f"error: key {identifier!r} is not strict base64")
    if len(raw) != 32 or base64.b64encode(raw).decode() != encoded:
        sys.exit(f"error: key {identifier!r} is not the canonical base64 of a 32-byte public key")
print(json.dumps(keys))
PYTHON
    )" || fail "ENTITLEMENT_PUBLIC_KEYS_FILE '$file' was rejected"
}

embed_entitlement_public_keys() {
    local plist="$1"
    plutil -insert "$ENTITLEMENT_PUBLIC_KEYS_INFO_KEY" -json "$ENTITLEMENT_PUBLIC_KEYS_JSON" "$plist"
}

licensing_summary() {
    if [[ -n "$ENTITLEMENT_PUBLIC_KEYS_FILE" ]]; then
        echo "embedded public verification keys"
    else
        echo "none (unrestricted $RELEASE_CHANNEL build)"
    fi
}

verify_dsym_matches() {
    local binary="$1"
    local dsym="$2"
    local binary_uuid
    local dsym_uuid
    binary_uuid="$(dwarfdump --uuid "$binary" | awk '{print $2}')"
    dsym_uuid="$(dwarfdump --uuid "$dsym" | awk '{print $2}')"
    dwarfdump --debug-info "$dsym" | awk '/DW_TAG_compile_unit/ { found=1 } END {exit !found}' ||
        fail "missing compile units in $(basename "$dsym")"
    [[ -n "$binary_uuid" && "$binary_uuid" == "$dsym_uuid" ]] ||
        fail "dSYM UUID for $(basename "$binary") ($dsym_uuid) does not match the packaged binary ($binary_uuid)"
}

verify_macho_arch() {
    local binary="$1"
    local archs
    archs="$(lipo -archs "$binary")"

    if [[ " $archs " != *" $ARCH "* ]]; then
        fail "$binary does not contain requested ARCH '$ARCH' (found: $archs)"
    fi

    if [[ "$RELEASE_CHANNEL" != "production" && "$archs" != "arm64" ]]; then
        fail "$RELEASE_CHANNEL builds must be arm64-only (found: $archs)"
    fi
}

verify_plist_value() {
    local actual
    actual="$(source_plist_value "$2" "$1")"
    [[ "$actual" == "$3" ]] || fail "$1 $2 is '$actual'; expected '$3'"
}

[[ -z "$ENTITLEMENT_PUBLIC_KEYS_FILE" ]] || ENTITLEMENT_PUBLIC_KEYS_FILE="$(normalize_path "$ENTITLEMENT_PUBLIC_KEYS_FILE")"
cd "$ROOT_DIR"
RELEASE_LABEL="${RELEASE_LABEL:-$(default_release_label)}"
BUILD_DIR="$(normalize_build_dir "$BUILD_DIR")"
validate_inputs
if [[ -n "$ENTITLEMENT_PUBLIC_KEYS_FILE" ]]; then
    validate_entitlement_public_keys_file "$ENTITLEMENT_PUBLIC_KEYS_FILE"
fi
FINAL_DIR="$ROOT_DIR/.build/dist"
derive_paths "$FINAL_DIR"

if is_dry_run; then
    echo "Dry run passed."
    echo "Channel: $RELEASE_CHANNEL"
    echo "Arch: $ARCH"
    echo "Signing: $([[ "$SIGN_IDENTITY" == "-" ]] && echo "ad hoc" || echo "$SIGN_IDENTITY")"
    echo "Hardened Runtime: $ENABLE_HARDENED_RUNTIME"
    echo "Notarize: $NOTARIZE"
    echo "Zip: $ZIP_PATH"
    echo "Dmg: $DMG_PATH"
    echo "dSYMs: $DSYM_ZIP_PATH"
    echo "Licensing: $(licensing_summary)"
    exit 0
fi

capture_source_revision
mkdir -p "$FINAL_DIR" "$BUILD_DIR"
stage_dir="$(mktemp -d "$FINAL_DIR/.release.XXXXXXXX")"
cleanup_stage() { rm -rf "$stage_dir"; }
trap cleanup_stage EXIT
derive_paths "$stage_dir"

if [[ ! -f "$ICON_FILE" ]]; then
    swift "$ROOT_DIR/Scripts/generate-app-icon.swift" >/dev/null
    [[ -f "$ICON_FILE" ]] || fail "app icon generation failed"
fi

build_app -c release --arch "$ARCH"

# Symbols are linked from the object files SwiftPM keeps beside the release build. Crash reports
# from a shipped build can only be symbolicated with the dSYMs made from this exact link.
rm -rf "$DSYM_DIR"
mkdir -p "$DSYM_DIR"
for executable in "$APP_NAME" "$SETTINGS_APP_NAME"; do
    ditto "$BUILD_BIN_DIR/$executable.dSYM" "$DSYM_DIR/$executable.dSYM"
done

assemble_app
cp "$MIGRATION_PLIST" "$RESOURCES_DIR/container-migration.plist"

for plist in "$INFO_PLIST" "$SETTINGS_INFO_PLIST"; do
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD" "$plist"
    verify_plist_value "$plist" CFBundleShortVersionString "$VERSION"
    verify_plist_value "$plist" CFBundleVersion "$BUILD"
done
/usr/libexec/PlistBuddy -c "Set :GlassEQReleaseLabel $RELEASE_LABEL" "$INFO_PLIST"
verify_plist_value "$INFO_PLIST" GlassEQReleaseLabel "$RELEASE_LABEL"
verify_no_unresolved_plist_tokens "$INFO_PLIST" "$SETTINGS_INFO_PLIST"
if [[ -n "$ENTITLEMENT_PUBLIC_KEYS_FILE" ]]; then
    embed_entitlement_public_keys "$INFO_PLIST"
fi

verify_macho_arch "$MACOS_DIR/$APP_NAME"
verify_macho_arch "$SETTINGS_MACOS_DIR/$SETTINGS_APP_NAME"

if [[ "$RELEASE_CHANNEL" == "production" ]]; then
    sign_app com.glasseq.app.settings --sign "$SIGN_IDENTITY" --options runtime --timestamp
else
    sign_app com.glasseq.app.settings --sign -
fi

verify_dsym_matches "$MACOS_DIR/$APP_NAME" "$DSYM_DIR/$APP_NAME.dSYM"
verify_dsym_matches "$SETTINGS_MACOS_DIR/$SETTINGS_APP_NAME" "$DSYM_DIR/$SETTINGS_APP_NAME.dSYM"
verify_signed_entitlements \
    "$APP_DIR" \
    com.apple.security.app-sandbox \
    com.apple.security.device.audio-input \
    com.apple.security.files.user-selected.read-write \
    com.apple.security.network.client
verify_signed_entitlements \
    "$SETTINGS_APP_DIR" \
    com.apple.security.app-sandbox \
    com.apple.security.inherit

APP_NOTARIZATION_ID="not notarized"
DMG_NOTARIZATION_ID="not notarized"
if [[ "$RELEASE_CHANNEL" == "production" ]]; then
    NOTARY_ZIP="$BUILD_DIR/$APP_NAME-$RELEASE_LABEL-macos26-$ARCH-notary-submit.zip"
    rm -f "$NOTARY_ZIP"
    ditto -c -k --keepParent --norsrc --noextattr --noqtn --noacl "$APP_DIR" "$NOTARY_ZIP"
    APP_NOTARIZATION_ID="$(notarize "$NOTARY_ZIP")"
    rm -f "$NOTARY_ZIP"
    xcrun stapler staple "$APP_DIR"
    verify_app_signatures "$APP_DIR"
    spctl --assess --type execute --verbose=4 "$APP_DIR"
fi

verify_source_revision_unchanged
rm -rf "$PACKAGE_DIR"
mkdir -p "$PACKAGE_DIR"
ditto "$APP_DIR" "$PACKAGE_APP_DIR"
verify_app_signatures "$PACKAGE_APP_DIR"
if [[ "$RELEASE_CHANNEL" == "production" ]]; then
    xcrun stapler validate "$PACKAGE_APP_DIR"
fi
cp "$LICENSE_FILE" "$PACKAGE_DIR/LICENSE"
cp "$TRADEMARKS_FILE" "$PACKAGE_DIR/TRADEMARKS.md"
create_source_archive

rm -f "$ZIP_PATH"
ditto -c -k --norsrc --noextattr --noqtn --noacl "$PACKAGE_DIR" "$ZIP_PATH"
verify_release_archive
write_checksum "$ZIP_PATH"
rm -f "$DSYM_ZIP_PATH"
ditto -c -k --norsrc --noextattr --noqtn --noacl "$DSYM_DIR" "$DSYM_ZIP_PATH"
write_checksum "$DSYM_ZIP_PATH"

# The disk image is the supported delivery artifact: the app, an Applications link for the drag
# install, and the same license and Corresponding Source access as the zip.
ln -s /Applications "$PACKAGE_DIR/Applications"
hdiutil create -volname "$APP_NAME" -srcfolder "$PACKAGE_DIR" -ov -format UDZO -quiet "$DMG_PATH"
if [[ "$RELEASE_CHANNEL" == "production" ]]; then
    codesign --force --sign "$SIGN_IDENTITY" --timestamp "$DMG_PATH"
    DMG_NOTARIZATION_ID="$(notarize "$DMG_PATH")"
    xcrun stapler staple "$DMG_PATH"
    xcrun stapler validate "$DMG_PATH"
    spctl --assess --type open --context context:primary-signature --verbose=4 "$DMG_PATH"
fi
verify_disk_image
write_checksum "$DMG_PATH"
write_release_evidence
# Evidence describes one complete set. Publish it last, after all verified files.
rm -f "$FINAL_DIR/$(basename "$EVIDENCE_PATH")"
mv "$ZIP_PATH" "$CHECKSUM_PATH" "$DSYM_ZIP_PATH" "$DSYM_ZIP_PATH.sha256" "$DMG_PATH" "$DMG_PATH.sha256" "$FINAL_DIR/"
mv "$EVIDENCE_PATH" "$FINAL_DIR/"
derive_paths "$FINAL_DIR"

cat <<EOF
App: $APP_DIR
Zip: $ZIP_PATH
Dmg: $DMG_PATH
dSYMs: $DSYM_ZIP_PATH
Evidence: $EVIDENCE_PATH
Licensing: $(licensing_summary)
Source revision: $SOURCE_REVISION
Corresponding Source: $SOURCE_ARCHIVE_NAME (inside the release Zip)
Checksum: $CHECKSUM_PATH
$(cat "$CHECKSUM_PATH")

Release verification ($RELEASE_CHANNEL):
  lipo -archs "$MACOS_DIR/$APP_NAME"
  codesign -d --entitlements :- "$APP_DIR"
  spctl --assess --type execute --verbose=4 "$APP_DIR"
EOF
if [[ "$RELEASE_CHANNEL" != "production" ]]; then
    echo "  Expected spctl result: rejected, because this build is ad hoc-signed and not notarized."
fi
