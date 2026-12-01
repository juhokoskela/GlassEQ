# Shared by the debug and release app builders.
APP_NAME="GlassEQ"
SETTINGS_APP_NAME="GlassEQSettings"
LICENSE_FILE="$ROOT_DIR/LICENSE"
ICON_FILE="$ROOT_DIR/Sources/GlassEQApp/Resources/GlassEQ.icns"

fail() {
    echo "error: $*" >&2
    exit 1
}

derive_app_paths() {
    APP_DIR="$BUILD_DIR/$APP_NAME.app"
    CONTENTS_DIR="$APP_DIR/Contents"
    MACOS_DIR="$CONTENTS_DIR/MacOS"
    RESOURCES_DIR="$CONTENTS_DIR/Resources"
    HELPERS_DIR="$CONTENTS_DIR/Helpers"
    INFO_PLIST="$CONTENTS_DIR/Info.plist"
    SETTINGS_APP_DIR="$HELPERS_DIR/$SETTINGS_APP_NAME.app"
    SETTINGS_CONTENTS_DIR="$SETTINGS_APP_DIR/Contents"
    SETTINGS_MACOS_DIR="$SETTINGS_CONTENTS_DIR/MacOS"
    SETTINGS_RESOURCES_DIR="$SETTINGS_CONTENTS_DIR/Resources"
    SETTINGS_INFO_PLIST="$SETTINGS_CONTENTS_DIR/Info.plist"
}

copy_spm_resources() {
    local bundle="$1" destination="$2" warn_missing="${3:-1}"
    local copied=0 resource

    for resource in "$BUILD_BIN_DIR/$bundle".{resources,bundle}; do
        [[ -e "$resource" ]] || continue
        cp -R "$resource" "$destination/"
        copied=1
    done

    if [[ "$copied" == 0 && "$warn_missing" == 1 ]]; then
        echo "warning: SwiftPM resource bundle was not found next to $APP_NAME" >&2
    fi
}

verify_no_unresolved_plist_tokens() {
    local plist
    for plist in "$@"; do
        if grep -q '\$(' "$plist"; then
            fail "$plist contains unresolved build setting placeholders"
        fi
    done
}

build_app() {
    swift build "$@" --product "$APP_NAME"
    swift build "$@" --product "$SETTINGS_APP_NAME"
    BUILD_BIN_DIR="$(swift build "$@" --show-bin-path)"
}

assemble_app() {
    rm -rf "$APP_DIR"
    mkdir -p "$MACOS_DIR" "$RESOURCES_DIR" "$HELPERS_DIR" "$SETTINGS_MACOS_DIR" "$SETTINGS_RESOURCES_DIR"

    cp "$BUILD_BIN_DIR/$APP_NAME" "$MACOS_DIR/$APP_NAME"
    cp "$BUILD_BIN_DIR/$SETTINGS_APP_NAME" "$SETTINGS_MACOS_DIR/$SETTINGS_APP_NAME"
    cp "$ROOT_DIR/Sources/GlassEQApp/Info.plist" "$INFO_PLIST"
    cp "$ROOT_DIR/Sources/GlassEQSettings/Info.plist" "$SETTINGS_INFO_PLIST"
    cp "$LICENSE_FILE" "$RESOURCES_DIR/LICENSE"
    if [[ -f "$ICON_FILE" ]]; then
        cp "$ICON_FILE" "$RESOURCES_DIR/GlassEQ.icns"
        cp "$ICON_FILE" "$SETTINGS_RESOURCES_DIR/GlassEQ.icns"
    fi
    copy_spm_resources GlassEQ_GlassEQApp "$RESOURCES_DIR"
    copy_spm_resources GlassEQSettings_GlassEQSettings "$SETTINGS_RESOURCES_DIR" 0
    local destination
    for destination in "$RESOURCES_DIR" "$SETTINGS_RESOURCES_DIR"; do
        copy_spm_resources GlassEQ_GlassEQSettingsUI "$destination"
        [[ -d "$destination/GlassEQ_GlassEQSettingsUI.bundle" ]] || fail "GlassEQSettingsUI resource bundle is missing from '$destination'"
    done

    chmod +x "$MACOS_DIR/$APP_NAME"
    chmod +x "$SETTINGS_MACOS_DIR/$SETTINGS_APP_NAME"
}

sign_app() {
    local helper_identifier="$1"
    shift
    codesign --force "$@" --identifier "$helper_identifier" --entitlements "$ROOT_DIR/GlassEQSettings.entitlements" "$SETTINGS_APP_DIR" >/dev/null
    codesign --force "$@" --entitlements "$ROOT_DIR/GlassEQ.entitlements" "$APP_DIR" >/dev/null
    verify_app_signatures "$APP_DIR"
}

verify_app_signatures() {
    local app="$1"
    codesign --verify --strict --verbose=2 "$app/Contents/Helpers/$SETTINGS_APP_NAME.app" >/dev/null ||
        fail "the settings helper in '$app' fails signature verification"
    codesign --verify --strict --verbose=2 "$app" >/dev/null || fail "'$app' fails signature verification"
}
