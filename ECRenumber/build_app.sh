#!/bin/bash
# 코드 수정 후 .app 재생성: ./build_app.sh
set -e
cd "$(dirname "$0")"

swift build -c release

APP="$HOME/Desktop/EC Renumber.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/ECRenumber "$APP/Contents/MacOS/ECRenumber"
cp Info.plist "$APP/Contents/Info.plist"
chmod +x "$APP/Contents/MacOS/ECRenumber"
codesign --force --deep --sign - "$APP"

echo "완료: $APP"
