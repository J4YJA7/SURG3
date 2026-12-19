#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

NAME="SURG3"
VERSION="${1:-1.0.0}"
APP="$ROOT/dist/$NAME.app"
DIST="$ROOT/dist"

mkdir -p "$DIST"

echo "==> Building universal binary ($VERSION)"
swift build -c release --arch arm64 --arch x86_64

BIN="$ROOT/.build/out/Products/Release/$NAME"
if [[ ! -f "$BIN" ]]; then
    BIN="$ROOT/.build/release/$NAME"
fi
if [[ ! -f "$BIN" ]]; then
    echo "error: built binary not found" >&2
    exit 1
fi

echo "==> Assembling $NAME.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/$NAME"
chmod +x "$APP/Contents/MacOS/$NAME"

iconutil -c icns "$ROOT/iconbuild/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>en</string>
	<key>CFBundleDisplayName</key>
	<string>$NAME</string>
	<key>CFBundleExecutable</key>
	<string>$NAME</string>
	<key>CFBundleIconFile</key>
	<string>AppIcon</string>
	<key>CFBundleIdentifier</key>
	<string>dev.j4yja7.surg3</string>
	<key>CFBundleName</key>
	<string>$NAME</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>$VERSION</string>
	<key>CFBundleVersion</key>
	<string>$VERSION</string>
	<key>CFBundleSupportedPlatforms</key>
	<array>
		<string>MacOSX</string>
	</array>
	<key>LSApplicationCategoryType</key>
	<string>public.app-category.utilities</string>
	<key>LSMinimumSystemVersion</key>
	<string>13.0</string>
	<key>NSHighResolutionCapable</key>
	<true/>
</dict>
</plist>
EOF

echo "==> Sealing bundle (ad-hoc signature)"
codesign --force --deep --sign - "$APP"
codesign --verify --deep --strict "$APP"

echo "==> Creating archives"
rm -f "$DIST/$NAME.zip" "$DIST/$NAME.dmg"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$DIST/$NAME.zip"
hdiutil create -volname "$NAME" -srcfolder "$APP" -ov -format UDZO "$DIST/$NAME.dmg" >/dev/null

echo "==> SHA-256"
shasum -a 256 "$DIST/$NAME.zip" "$DIST/$NAME.dmg"

echo "Done: $APP"
