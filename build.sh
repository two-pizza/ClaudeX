#!/bin/bash
# Сборка ClaudeX.app. С флагом --install кладёт готовый бандл в ~/Applications и перезапускает.
# Установленную сборку Xcode с виджетом --install заменяет только вместе с --replace-widget:
# здесь виджет не собирается.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
NAME="ClaudeX"
# One source of truth for the version: project.yml (the Xcode build reads the same keys).
VERSION="$(sed -n 's/^ *MARKETING_VERSION: *"\([^"]*\)".*/\1/p' "$ROOT/project.yml")"
BUILD_NUMBER="$(sed -n 's/^ *CURRENT_PROJECT_VERSION: *"\([^"]*\)".*/\1/p' "$ROOT/project.yml")"
VERSION="${VERSION:-0.0.0}"; BUILD_NUMBER="${BUILD_NUMBER:-1}"
APP="$ROOT/build/$NAME.app"
INSTALL_DIR="$HOME/Applications"
INSTALLED="$INSTALL_DIR/$NAME.app"

INSTALL=0; REPLACE_WIDGET=0
for arg in "$@"; do
    case "$arg" in
        --install)        INSTALL=1 ;;
        --replace-widget) REPLACE_WIDGET=1 ;;
        *) echo "Неизвестный параметр: $arg" >&2; exit 2 ;;
    esac
done
if [ "$INSTALL" = 1 ] && [ "$REPLACE_WIDGET" = 0 ] \
   && [ -d "$INSTALLED/Contents/PlugIns/ClaudeXWidget.appex" ]; then
    echo "В $INSTALLED стоит сборка с виджетом, а build.sh собирает приложение без него." >&2
    echo "Заменить всё равно: ./build.sh --install --replace-widget" >&2
    exit 1
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>            <string>$NAME</string>
    <key>CFBundleDisplayName</key>     <string>ClaudeX</string>
    <key>CFBundleIdentifier</key>      <string>me.andrey.$NAME</string>
    <key>CFBundleExecutable</key>      <string>$NAME</string>
    <key>CFBundleIconFile</key>        <string>ClaudeX</string>
    <key>CFBundlePackageType</key>     <string>APPL</string>
    <key>CFBundleShortVersionString</key> <string>${VERSION}</string>
    <key>CFBundleVersion</key>         <string>${BUILD_NUMBER}</string>
    <key>LSMinimumSystemVersion</key>  <string>13.0</string>
    <key>LSUIElement</key>             <true/>
    <key>NSHighResolutionCapable</key> <true/>
</dict>
</plist>
PLIST

cp "$ROOT/Resources/ClaudeX.icns" "$APP/Contents/Resources/"

echo "==> Компиляция"
swiftc -O -whole-module-optimization \
       -target arm64-apple-macos13.0 \
       -o "$APP/Contents/MacOS/$NAME" \
       $(find "$ROOT/Sources/Shared" "$ROOT/Sources/App" -name '*.swift')

# Подпись обязательна: без неё SMAppService откажется регистрировать автозапуск.
# CLAUDEX_SIGN_IDENTITY="Developer ID Application: ..." - подпись для релиза
# (hardened runtime и метка времени нужны для заверения Apple, см. release.sh).
if [ -n "${CLAUDEX_SIGN_IDENTITY:-}" ]; then
    echo "==> Подпись ($CLAUDEX_SIGN_IDENTITY)"
    codesign --force --options runtime --timestamp --sign "$CLAUDEX_SIGN_IDENTITY" \
             --identifier "me.andrey.$NAME" "$APP"
else
    echo "==> Подпись (ad-hoc)"
    codesign --force --sign - --identifier "me.andrey.$NAME" "$APP"
fi

if [ "$INSTALL" = 1 ]; then
    echo "==> Установка в $INSTALL_DIR"
    mkdir -p "$INSTALL_DIR"
    # Копируем рядом до остановки приложения: сбой копирования не трогает установленное.
    STAGED="$INSTALL_DIR/.$NAME.app.new"
    PREVIOUS="$INSTALL_DIR/.$NAME.app.old"
    # Замена прервалась на полпути в прошлый раз: прежнее приложение - единственное.
    if [ ! -e "$INSTALLED" ] && [ -e "$PREVIOUS" ]; then mv "$PREVIOUS" "$INSTALLED"; fi
    rm -rf "$STAGED" "$PREVIOUS"
    trap 'rm -rf "$STAGED"' EXIT
    cp -R "$APP" "$STAGED"
    pkill -x "$NAME" 2>/dev/null || true
    # Ждём фактического завершения: иначе open ловит -600 на ещё живом процессе.
    for _ in $(seq 1 30); do pgrep -x "$NAME" >/dev/null || break; sleep 0.1; done
    if pgrep -x "$NAME" >/dev/null; then
        echo "$NAME не завершился - установленная копия не изменена." >&2
        exit 1
    fi
    if [ -e "$INSTALLED" ]; then mv "$INSTALLED" "$PREVIOUS"; fi
    if ! mv "$STAGED" "$INSTALLED"; then
        if [ -e "$PREVIOUS" ]; then mv "$PREVIOUS" "$INSTALLED"; fi
        echo "Не удалось заменить $INSTALLED - прежняя копия возвращена." >&2
        exit 1
    fi
    rm -rf "$PREVIOUS"
    open "$INSTALLED"
    echo "==> Запущено из $INSTALLED"
else
    echo "==> Собрано: $APP"
    echo "    Запуск: open '$APP'   |   Установка: ./build.sh --install"
fi
