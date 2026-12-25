#!/bin/bash
# Заверенный архив menu bar-приложения для релиза на GitHub:
# тесты -> сборка с подписью Developer ID -> заверение Apple -> прикрепление -> zip.
# Публикацию (тег, gh release) скрипт не делает.
#
# Нужно: сертификат "Developer ID Application" в Keychain и ключ App Store
# Connect API. Переменные (значения - не в репозитории):
#   CLAUDEX_SIGN_IDENTITY  "Developer ID Application: Name (TEAMID)"
#   ASC_KEY_PATH           путь к AuthKey_XXXX.p8
#   ASC_KEY_ID             id ключа
#   ASC_ISSUER_ID          issuer id
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
NAME="ClaudeX"
VERSION="$(sed -n 's/^ *MARKETING_VERSION: *"\([^"]*\)".*/\1/p' "$ROOT/project.yml")"
: "${CLAUDEX_SIGN_IDENTITY:?нужна подпись Developer ID}"
: "${ASC_KEY_PATH:?}" "${ASC_KEY_ID:?}" "${ASC_ISSUER_ID:?}"

APP="$ROOT/build/$NAME.app"
ZIP="$ROOT/build/$NAME-$VERSION-menubar.zip"

# Архив с именем релиза появляется только после всех проверок.
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
rm -f "$ZIP"

echo "==> Тесты"
# XCTest есть только в Xcode; выбранными могут быть Command Line Tools.
XCODE="/Applications/Xcode.app/Contents/Developer"
if [ -z "${DEVELOPER_DIR:-}" ] && [[ "$(xcode-select -p)" == *CommandLineTools* ]] && [ -d "$XCODE" ]; then
    DEVELOPER_DIR="$XCODE" swift test --package-path "$ROOT"
else
    swift test --package-path "$ROOT"
fi

"$ROOT/build.sh"
codesign --verify --strict "$APP"

echo "==> Заверение Apple"
ditto -c -k --keepParent "$APP" "$WORK/$NAME-submit.zip"
xcrun notarytool submit "$WORK/$NAME-submit.zip" --key "$ASC_KEY_PATH" --key-id "$ASC_KEY_ID" \
      --issuer "$ASC_ISSUER_ID" --wait --timeout 30m

echo "==> Прикрепление и проверка"
xcrun stapler staple "$APP"
spctl --assess --type execute --verbose "$APP"

# Архив пересобирается: в нём должно быть приложение с прикреплённым заверением.
ditto -c -k --keepParent "$APP" "$WORK/$NAME.zip"
mv "$WORK/$NAME.zip" "$ZIP"
echo "==> Готово: $ZIP"
