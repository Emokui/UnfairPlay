# All build, test and packaging entry points share a single release identity.
mkdir -p build
DESK_VERSION="$(plutil -extract CFBundleShortVersionString raw Info.plist)"
DESK_BUILD="$(plutil -extract CFBundleVersion raw Info.plist)"
DESK_ID="$(plutil -extract CFBundleIdentifier raw Info.plist)"
DESK_RELEASE="$DESK_VERSION-$DESK_BUILD"
DESK_APP="$PWD/../UnfairPlay-$DESK_RELEASE.app"
DESK_IMAGE="$PWD/../UnfairPlay-$DESK_VERSION.dmg"
DESK_IMAGE_STAMP="$PWD/build/image-$DESK_VERSION.release"
DESK_MANIFEST="$PWD/build/desktop-$DESK_RELEASE.sha256"
DESK_IPATOOL_VERSION="2.8.0-desk.12"
desk_swift_preflight() {
  local sdk="$(xcrun --sdk macosx --show-sdk-path)"
  local ax="$sdk/System/Library/Frameworks/Accessibility.framework/Headers"
  DESK_SWIFT=(-sdk "$sdk" -target arm64-apple-macos14.0 -swift-version 5 -strict-concurrency=complete -warnings-as-errors -parse-as-library -module-cache-path "$PWD/build/swift-$DESK_BUILD")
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
  if [[ "$("$bundle/Contents/Resources/Tools/ipatool" --version)" != "ipatool version $DESK_IPATOOL_VERSION" ]]; then
    print -u2 '登录工具与桌面端构建不匹配。'
    return 1
  fi
  print "已核对 $bundle  $DESK_VERSION ($DESK_BUILD)"
}

# Publish an app and its manifest as a pair. Refuse an unrecognized prior
# destination before any move. On failure, keep either the original pair in
# place or an explicit recovery directory, never delete the only good copy.
desk_publish_app() (
  set -eu -o pipefail
  local candidate="$1" dest="$DESK_APP" manifest="$DESK_MANIFEST"
  local temp old staged candidate_id manifest_id
  [[ -d "$candidate" && ! -L "$candidate" && "$candidate" != "$dest" ]] || return 1
  [[ ! -L "$dest" && ! -L "$manifest" ]] || { print -u2 '应用或清单为链接，已停止替换。'; return 1; }
  local replacing=0
  if [[ -e "$dest" || -e "$manifest" ]]; then
    if [[ ! -d "$dest" || ! -f "$manifest" ]] || ! desk_verify_app "$dest"; then
      print -u2 "无法确认原应用和清单，原文件已保留。  $dest"
      return 1
    fi
    replacing=1
  fi
  temp="$(mktemp -d "${manifest:h}/desk-previous.XXXXXX")" || return 1
  old="$temp/UnfairPlay.app"
  staged="$temp/candidate.sha256"
  local complete=0
  trap '
    rc=$?
    if (( ! complete )); then
      restored=1
      if [[ ! -e "$candidate" && -d "$dest" && ! -L "$dest" &&
            "$(stat -f "%d:%i" "$dest")" == "${candidate_id:-}" ]]; then
        mv "$dest" "$candidate" || restored=0
      fi
      if [[ ! -e "$staged" && -f "$manifest" && ! -L "$manifest" &&
            "$(stat -f "%d:%i" "$manifest")" == "${manifest_id:-}" ]]; then
        mv "$manifest" "$staged" || restored=0
      fi
      if [[ -e "$old" ]]; then
        [[ ! -e "$dest" && ! -L "$dest" ]] && mv "$old" "$dest" || restored=0
      fi
      if [[ -e "$temp/old.sha256" ]]; then
        [[ ! -e "$manifest" && ! -L "$manifest" ]] && mv "$temp/old.sha256" "$manifest" || restored=0
      fi
      if (( ! restored )); then
        print -u2 "回滚未完成，请保留并检查  $temp"
        exit 1
      fi
      rm -f -- "$staged"
      rmdir "$temp" || exit 1
    fi
    exit "$rc"
  ' EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
  desk_bundle_manifest "$candidate" > "$staged" || return 1
  (DESK_MANIFEST="$staged"; desk_verify_app "$candidate") || return 1
  candidate_id="$(stat -f '%d:%i' "$candidate")" || return 1
  manifest_id="$(stat -f '%d:%i' "$staged")" || return 1
  if (( replacing )); then
    mv "$dest" "$old" || return 1
    mv "$manifest" "$temp/old.sha256" || return 1
    (DESK_MANIFEST="$temp/old.sha256"; desk_verify_app "$old") || return 1
  fi
  [[ ! -e "$dest" && ! -L "$dest" && ! -e "$manifest" && ! -L "$manifest" ]] || return 1
  mv "$candidate" "$dest" || return 1
  mv "$staged" "$manifest" || return 1
  desk_verify_app "$dest" || return 1
  complete=1
  if (( replacing )); then
    rm -rf -- "$old" || return 1
    rm -f -- "$temp/old.sha256" || return 1
  fi
  rmdir "$temp" || return 1
)

# The same version and build number can be compiled more than once.
desk_image_identity() (
  set -eu -o pipefail
  local image="$1" manifest="$2" image_hash manifest_hash
  [[ -s "$image" && -s "$manifest" ]] || return 1
  image_hash="$(shasum -a 256 -- "$image" | cut -d ' ' -f 1)" || return 1
  manifest_hash="$(shasum -a 256 -- "$manifest" | cut -d ' ' -f 1)" || return 1
  print -r -- "$DESK_RELEASE  $image_hash  $manifest_hash"
)

# Verify that the checksum manifest matches the single expected "<sha256>  <filename>\n" record byte-for-byte.
desk_verify_image_checksum() (
  set -eu -o pipefail
  local image="${1:A}" checksum_file="${2:-${1:A:r}-SHA256SUMS.txt}" expected_hash
  [[ -f "$image" && ! -L "$image" && -s "$image" ]] || return 1
  [[ -f "$checksum_file" && ! -L "$checksum_file" && -s "$checksum_file" ]] || return 1
  expected_hash="$(shasum -a 256 -- "$image" | cut -d ' ' -f 1)" || return 1
  [[ "${#expected_hash}" -eq 64 && "$expected_hash" != *[^0-9a-f]* ]] || return 1
  printf '%s  %s\n' "$expected_hash" "${image:t}" | cmp -s - "$checksum_file" || return 1
  (cd -- "${image:h}" && shasum -a 256 -c "${checksum_file:t}" >/dev/null 2>&1)
)

desk_image_is_synced() {
  local image="$1" identity
  [[ -f "$image" && ! -L "$image" && -s "$DESK_IMAGE_STAMP" ]] &&
    identity="$(desk_image_identity "$image" "$DESK_MANIFEST" 2>/dev/null)" &&
    [[ "$(cat "$DESK_IMAGE_STAMP")" == "$identity" ]] &&
    desk_verify_image_checksum "$image" "${image:r}-SHA256SUMS.txt"
}

desk_image_status() {
  local image="$1"
  if [[ ! -f "$image" ]]; then
    print -r -- "状态  尚未生成镜像，运行 ./package-dmg.sh 可打包 $DESK_VERSION ($DESK_BUILD)"
  elif desk_image_is_synced "$image"; then
    print -r -- "状态  现有镜像已同步为 $DESK_VERSION ($DESK_BUILD)"
  else
    print -r -- "状态  现有镜像尚未同步至 $DESK_VERSION ($DESK_BUILD)，发布前请运行 ./package-dmg.sh"
  fi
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

# The stage is beside the release so the final moves are same-volume renames.
# Keep the previous files until both replacements and the final checksum pass.
desk_publish_image() (
  set -eu
  local candidate="$1" output="$2"
  local checksum="${output:r}-SHA256SUMS.txt"
  local candidate_checksum="${candidate:r}-SHA256SUMS.txt"
  local backup target image_existed=0 checksum_existed=0 replacing=0
  [[ "${candidate:t}" == "${output:t}" && -s "$candidate" && -s "$candidate_checksum" ]] || return 1
  desk_verify_image_checksum "$candidate" "$candidate_checksum" || return 1
  for target in "$output" "$checksum"; do
    if [[ -L "$target" || ( -e "$target" && ! -f "$target" ) ]]; then
      print -u2 "发布路径不是普通文件  $target"
      return 1
    fi
  done
  backup="$(mktemp -d "${output:h}/.dmg-backup.XXXXXX")" || return 1
  trap '
    exit_code=$?
    if (( replacing )); then
      restored=1
      if (( image_existed )); then
        cp -p "$backup/${output:t}" "$candidate" && mv -f "$candidate" "$output" || restored=0
      else
        rm -f "$output" || restored=0
      fi
      if (( checksum_existed )); then
        cp -p "$backup/${checksum:t}" "$candidate_checksum" && mv -f "$candidate_checksum" "$checksum" || restored=0
      else
        rm -f "$checksum" || restored=0
      fi
      if (( ! restored )); then
        print -u2 "回滚未完成，旧文件保存在 $backup"
        exit 1
      fi
    fi
    rm -rf "$backup"
    exit "$exit_code"
  ' EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
  if [[ -f "$output" ]]; then
    cp -p "$output" "$backup/" || return 1
    image_existed=1
  fi
  if [[ -f "$checksum" ]]; then
    cp -p "$checksum" "$backup/" || return 1
    checksum_existed=1
  fi
  replacing=1
  mv -f "$candidate" "$output" || return 1
  mv -f "$candidate_checksum" "$checksum" || return 1
  desk_verify_image_checksum "$output" "$checksum" || return 1
  replacing=0
)
