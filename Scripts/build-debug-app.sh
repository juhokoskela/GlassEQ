#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT_DIR/Scripts/app-bundle.sh"
BUILD_DIR="$ROOT_DIR/.build/debug-app"
derive_app_paths
DEBUG_BUNDLE_ID="com.glasseq.app.debug"

cd "$ROOT_DIR"

build_app
assemble_app
# Keep qualification profiles and capture permission in a separate sandbox.
plutil -replace CFBundleIdentifier -string "$DEBUG_BUNDLE_ID" "$INFO_PLIST"
plutil -replace CFBundleDisplayName -string "GlassEQ Debug" "$INFO_PLIST"
plutil -replace CFBundleIdentifier -string "$DEBUG_BUNDLE_ID.settings" "$SETTINGS_INFO_PLIST"
verify_no_unresolved_plist_tokens "$INFO_PLIST" "$SETTINGS_INFO_PLIST"

sign_app "$DEBUG_BUNDLE_ID.settings" --sign -

echo "$APP_DIR"
