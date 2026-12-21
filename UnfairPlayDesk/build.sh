#!/bin/zsh
set -eu
umask 077
cd -- "${0:A:h}"
TOOLS="${1:-}"
source ./build-config.sh
desk_swift_preflight
DEST="$DESK_APP"
APP="$(mktemp -d "$PWD/build/desk-stage.XXXXXX")/UnfairPlay.app"
export MACOSX_DEPLOYMENT_TARGET=14.0
SIGNING_IDENTITY="${DESK_SIGNING_IDENTITY:--}"
export CGO_CFLAGS="${CGO_CFLAGS:-} -mmacosx-version-min=14.0"
export CGO_LDFLAGS="${CGO_LDFLAGS:-} -mmacosx-version-min=14.0"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/Tools"
if [[ "$TOOLS" == "--desktop-only" ]]; then
  BASE="${2:?请指定已签名的本项目应用包}"
  [[ "$(plutil -extract CFBundleIdentifier raw "$BASE/Contents/Info.plist")" == "$DESK_ID" ]] || exit 1
  codesign --verify --deep --strict "$BASE"
  ditto "$BASE/Contents/Resources/Tools" "$APP/Contents/Resources/Tools"
else
  GO_TOOL="${DESK_GO_BINARY:-$PWD/build/go-runtime/go/bin/go}"
  if [[ ! -x "$GO_TOOL" ]]; then GO_TOOL="$(command -v go)"; fi
  PROJECT_DIR="$PWD"
  (
    cd Vendor/ipatool
    CLANG_MODULE_CACHE_PATH="$PROJECT_DIR/build/clang-cache" GOCACHE="$PROJECT_DIR/build/go-cache" GOMODCACHE="$PROJECT_DIR/build/go-mod" "$GO_TOOL" build -trimpath -buildvcs=false -ldflags '-X github.com/majd/ipatool/v2/cmd.version=2.8.0-desk.10' -o "$PROJECT_DIR/build/ipatool" .
  )
  (
    cd Vendor/unfairplay
    CLANG_MODULE_CACHE_PATH="$PROJECT_DIR/build/clang-cache" GOCACHE="$PROJECT_DIR/build/go-cache" GOMODCACHE="$PROJECT_DIR/build/go-mod" "$GO_TOOL" build -trimpath -o "$PROJECT_DIR/build/modelcheck" ./cmd/modelcheck
    if [[ -z "$TOOLS" ]]; then
      CLANG_MODULE_CACHE_PATH="$PROJECT_DIR/build/clang-cache" GOCACHE="$PROJECT_DIR/build/go-cache" GOMODCACHE="$PROJECT_DIR/build/go-mod" "$GO_TOOL" build -trimpath -o "$PROJECT_DIR/build/unfairplay" ./cmd/unfairplay
    fi
  )
  ENGINE="$PWD/build/unfairplay"
  if [[ -n "$TOOLS" ]]; then ENGINE="$TOOLS/unfairplay"; fi
  cp build/modelcheck build/ipatool "$ENGINE" "$APP/Contents/Resources/Tools/"
  for binary in "$APP/Contents/Resources/Tools/modelcheck" "$APP/Contents/Resources/Tools/ipatool" "$APP/Contents/Resources/Tools/unfairplay"; do
    chmod 755 "$binary"
    codesign --force --sign "$SIGNING_IDENTITY" --identifier "local.unfairplay.${binary:t}" "$binary"
  done
  TOOL_SHA="$(shasum -a 256 "$APP/Contents/Resources/Tools/unfairplay" | cut -d ' ' -f 1)"
  clang -mmacosx-version-min=14.0 -Wall -Wextra -Wno-deprecated-declarations -DDESK_ROOT_ONLY -DUNFAIRPLAY_SHA256=\"${TOOL_SHA}\" Sources/authorize.c -framework Security -framework CoreFoundation -o build/root-helper
  codesign --force --sign "$SIGNING_IDENTITY" --identifier local.unfairplay.root-helper build/root-helper
  ROOT_SHA="$(shasum -a 256 build/root-helper | cut -d ' ' -f 1)"
  clang -mmacosx-version-min=14.0 -Wall -Wextra -Wno-deprecated-declarations -DROOT_HELPER_SHA256=\"${ROOT_SHA}\" -DUNFAIRPLAY_SHA256=\"${TOOL_SHA}\" Sources/authorize.c -framework Security -framework CoreFoundation -o build/authorize
  clang -mmacosx-version-min=14.0 -Wall -Wextra Sources/worker.c -o build/worker
  cp build/root-helper build/authorize build/worker "$APP/Contents/Resources/Tools/"
  for binary in "$APP/Contents/Resources/Tools/authorize" "$APP/Contents/Resources/Tools/worker"; do
    chmod 755 "$binary"
    codesign --force --sign "$SIGNING_IDENTITY" --identifier "local.unfairplay.${binary:t}" "$binary"
  done
fi
GO_TOOL="${DESK_GO_BINARY:-$PWD/build/go-runtime/go/bin/go}"
if [[ ! -x "$GO_TOOL" ]]; then GO_TOOL="$(command -v go)"; fi
LAN="$APP/Contents/Resources/Tools/lan-share"
IOSSYNC="$APP/Contents/Resources/Tools/ios-sync"
PROJECT_DIR="$PWD"
(cd LANInstaller && CGO_ENABLED=0 GOCACHE="$PROJECT_DIR/build/go-cache" GOMODCACHE="$PROJECT_DIR/build/go-mod" "$GO_TOOL" build -mod=readonly -trimpath -buildvcs=false -o "$LAN" .)
codesign --force --sign "$SIGNING_IDENTITY" --identifier local.unfairplay.lan-share "$LAN"
(cd DeviceSync && CGO_ENABLED=0 GOCACHE="$PROJECT_DIR/build/go-cache" GOMODCACHE="$PROJECT_DIR/build/go-mod" "$GO_TOOL" build -mod=readonly -trimpath -buildvcs=false -o "$IOSSYNC" .)
codesign --force --sign "$SIGNING_IDENTITY" --identifier local.unfairplay.ios-sync "$IOSSYNC"
xcrun swiftc "${DESK_SWIFT[@]}" -O Sources/*.swift -o "$APP/Contents/MacOS/UnfairPlayDesk" -framework SwiftUI -framework AppKit -framework Security
mkdir -p "$APP/Contents/Resources/Licenses"
cp Licenses/* "$APP/Contents/Resources/Licenses/"
cp Info.plist "$APP/Contents/Info.plist"
cp Assets/AppIcon.icns Assets/AppIcon.png "$APP/Contents/Resources/"
chmod -R u=rwX,go=rX "$APP"
codesign --force --sign "$SIGNING_IDENTITY" "$APP"
chmod 644 "$APP/Contents/_CodeSignature/CodeResources"
codesign --verify --deep --strict "$APP"
"$APP/Contents/MacOS/UnfairPlayDesk" --self-check
if [[ -e "$DEST" ]]; then
  PREVIOUS="$(mktemp -d "$PWD/build/desk-previous.XXXXXX")/UnfairPlay.app"
  mv "$DEST" "$PREVIOUS"
fi
if ! mv "$APP" "$DEST"; then
  if [[ -n "${PREVIOUS:-}" ]]; then mv "$PREVIOUS" "$DEST"; fi
  exit 1
fi
desk_bundle_manifest "$DEST" > "$DESK_MANIFEST.tmp"
mv "$DESK_MANIFEST.tmp" "$DESK_MANIFEST"
desk_verify_app "$DEST"
print "已生成 ${DEST:A}"
