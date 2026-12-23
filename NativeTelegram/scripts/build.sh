#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
command -v xcodegen >/dev/null || brew install xcodegen
xcodegen generate
xcodebuild -project AccessiGramNative.xcodeproj -scheme AccessiGramNative -configuration Release -sdk iphoneos -derivedDataPath build CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" build
mkdir -p dist/Payload
cp -R build/Build/Products/Release-iphoneos/AccessiGramNative.app dist/Payload/
# Check the finished app and extension, not just their source plists.
for plist in dist/Payload/AccessiGramNative.app/{Info.plist,PlugIns/AccessiGramShareExtension.appex/Info.plist}; do
  [[ "$(plutil -extract CFBundleDevelopmentRegion raw -o - "$plist")" == "zh-Hant" ]]
  [[ "$(plutil -extract CFBundleLocalizations.0 raw -o - "$plist")" == "zh-Hant" ]]
  [[ "$(plutil -extract CFBundleLocalizations.1 raw -o - "$plist")" == "zh-Hans" ]]
  [[ "$(plutil -extract CFBundleLocalizations.2 raw -o - "$plist")" == "en" ]]
done
if [[ -n "${TELEGRAM_API_ID:-}" && -n "${TELEGRAM_API_HASH:-}" ]]; then
  plutil -replace TelegramAPIID -string "$TELEGRAM_API_ID" dist/Payload/AccessiGramNative.app/Info.plist
  plutil -replace TelegramAPIHash -string "$TELEGRAM_API_HASH" dist/Payload/AccessiGramNative.app/Info.plist
  # The Share Extension has its own sandbox and Keychain. Bundle the same
  # public Telegram API application credentials in BOTH targets to avoid
  # asking the user to type them twice (this is not account authorization).
  SHARE_INFO="dist/Payload/AccessiGramNative.app/PlugIns/AccessiGramShareExtension.appex/Info.plist"
  plutil -replace TelegramAPIID -string "$TELEGRAM_API_ID" "$SHARE_INFO"
  plutil -replace TelegramAPIHash -string "$TELEGRAM_API_HASH" "$SHARE_INFO"
fi
rm -f dist/AccessiGramNative-unsigned.ipa
(cd dist && zip -qyr AccessiGramNative-unsigned.ipa Payload)
echo "Unsigned IPA: dist/AccessiGramNative-unsigned.ipa"
