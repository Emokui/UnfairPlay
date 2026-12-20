# Sourced from the desktop project directory by the three zsh entry points.
mkdir -p build
DESK_VERSION="$(plutil -extract CFBundleShortVersionString raw Info.plist)"
DESK_BUILD="$(plutil -extract CFBundleVersion raw Info.plist)"
DESK_ID="$(plutil -extract CFBundleIdentifier raw Info.plist)"
DESK_APP="$PWD/../UnfairPlay-$DESK_VERSION.app"
DESK_MANIFEST="$PWD/build/desktop-$DESK_VERSION-$DESK_BUILD.sha256"
desk_swift_preflight() {
  local sdk="$(xcrun --sdk macosx --show-sdk-path)"
  local ax="$sdk/System/Library/Frameworks/Accessibility.framework/Headers"
  DESK_SWIFT=(-sdk "$sdk" -target arm64-apple-macos14.0 -swift-version 5 -parse-as-library -module-cache-path "$PWD/build/swift-$DESK_BUILD")
  if [[ ! -r "$ax/AXTechnology.h" ]] && grep -q 'AXTechnology.h' "$ax/AXRequest.h"; then
    if [[ "$(xcrun --sdk macosx --show-sdk-version)" != 27.2 ]]; then
      print -u2 '当前 SDK 缺少 AXTechnology.h，请选择完整匹配的 SDK。'
      return 1
    fi
    print -u2 'SDK 27.2 缺少 AXTechnology.h，使用项目内兼容声明。'
    DESK_SWIFT+=(-I "$PWD/Compatibility/MacOSX27.2")
  fi
  xcrun swiftc --version
  print "SDK $sdk"
  print 'import SwiftUI\nimport AppKit' | xcrun swiftc "${DESK_SWIFT[@]}" -typecheck -
}
desk_bundle_manifest() {
  (cd "$1/Contents" && shasum -a 256 Info.plist MacOS/UnfairPlayDesk Resources/Tools/* _CodeSignature/CodeResources)
}
desk_verify_app() {
  local bundle="${1:A}" info="$1/Contents/Info.plist"
  if [[ ! -f "$info" || "$(plutil -extract CFBundleIdentifier raw "$info")" != "$DESK_ID" ||
        "$(plutil -extract CFBundleShortVersionString raw "$info")" != "$DESK_VERSION" ||
        "$(plutil -extract CFBundleVersion raw "$info")" != "$DESK_BUILD" ]]; then
    print -u2 "目标缺失或版本不匹配，请先构建 $DESK_VERSION ($DESK_BUILD)  $bundle"
    return 1
  fi
  codesign --verify --deep --strict "$bundle" || return 1
  if [[ ! -s "$DESK_MANIFEST" ]] || ! desk_bundle_manifest "$bundle" | cmp -s - "$DESK_MANIFEST"; then
    print -u2 '构建清单缺失或内容不一致，请重新构建。'
    return 1
  fi
  print "已核对 $bundle  $DESK_VERSION ($DESK_BUILD)"
}

# Write the manifest beside a verified image, with a portable relative filename.
desk_image_checksum() (
  set -eu
  local image="${1:A}" sums
  [[ -f "$image" && -s "$image" ]] || { print -u2 "镜像缺失或为空：$image"; return 1; }
  cd -- "${image:h}"
  sums="$(mktemp "./.${image:t:r}-SHA256SUMS.XXXXXX")"
  trap 'rm -f "$sums"' EXIT
  shasum -a 256 -- "${image:t}" > "$sums"
  shasum -a 256 -c "$sums"
  chmod 644 "$sums"
  mv -f "$sums" "${image:t:r}-SHA256SUMS.txt"
)
