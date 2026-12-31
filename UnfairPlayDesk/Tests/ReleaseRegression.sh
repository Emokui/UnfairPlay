#!/bin/zsh
set -eu
cd -- "${0:A:h:h}"
source ./build-config.sh
scratch="$(mktemp -d /private/tmp/unfairplay-check-release.XXXXXX)"
trap 'rm -rf "$scratch"' EXIT
for name in search-and-download account-and-model decrypt-and-verify; do
  file="docs/screenshots/$name.png"
  grep -Fq "$file" ../README.md
  [[ -s "../$file" ]]
  sips -g format "../$file" | grep -q 'format: png'
done
print 'PASS  README screenshots'
[[ "${DESK_APP:t}" == "UnfairPlay-$DESK_VERSION-$DESK_BUILD.app" ]]
[[ "${DESK_IMAGE:t}" == "UnfairPlay-$DESK_VERSION.dmg" ]]
[[ "${DESK_MANIFEST:t}" == "desktop-$DESK_VERSION-$DESK_BUILD.sha256" ]]
# Exercise the version gate even on machines without a built app.
fixture="$scratch/UnfairPlay-old.app"
mkdir -p "$fixture/Contents"
cp Info.plist "$fixture/Contents/Info.plist"
plutil -replace CFBundleShortVersionString -string 0.0.1 "$fixture/Contents/Info.plist"
if ./package-dmg.sh --check "$fixture" >"$scratch/old.log" 2>&1; then exit 1; fi
grep -Fq '目标缺失或版本不匹配' "$scratch/old.log"
print 'PASS  Packaging rejects a mismatched application version'
if [[ -d "$DESK_APP" ]]; then
  desk_verify_app "$DESK_APP"
  check_rc=0
  ./package-dmg.sh --check > "$scratch/selection.txt" || check_rc=$?
  grep -Fqx "已核对 ${DESK_APP:A}  $DESK_VERSION ($DESK_BUILD)" "$scratch/selection.txt"
  grep -Fqx "清单  ${DESK_MANIFEST:A}" "$scratch/selection.txt"
  grep -Fqx "镜像  ${DESK_IMAGE:A}" "$scratch/selection.txt"
  expected_status="$(desk_image_status "$DESK_IMAGE")"
  grep -Fqx "$expected_status" "$scratch/selection.txt"
  if desk_image_is_synced "$DESK_IMAGE"; then
    (( check_rc == 0 ))
  else
    (( check_rc == 1 ))
  fi
  # Also check actual prior releases, regardless of their marketing version.
  for old in ../UnfairPlay*.app(N/) ../版本存档/UnfairPlay*.app(N/); do
    info="$old/Contents/Info.plist"
    [[ -f "$info" ]] || continue
    version="$(plutil -extract CFBundleShortVersionString raw "$info")"
    build="$(plutil -extract CFBundleVersion raw "$info")"
    [[ "$version" != "$DESK_VERSION" || "$build" != "$DESK_BUILD" ]] || continue
    if ./package-dmg.sh --check "$old" >"$scratch/old.log" 2>&1; then exit 1; fi
    grep -Fq '目标缺失或版本不匹配' "$scratch/old.log"
    print -r -- "已拒绝旧应用  $old"
  done
  print 'PASS  Packaging preflight and desktop tests select the same build, manifest and image'
  if (DESK_MANIFEST="$scratch/unrelated.sha256"; print invalid > "$DESK_MANIFEST"; desk_verify_app "$DESK_APP" 2>/dev/null); then exit 1; fi
  print 'PASS  Build-specific app, image, worker and manifest, old or mismatched targets rejected'
else
  print 'SKIP  No built app for release identity check'
fi
# A source checkout may lack release artifacts. The final release directory
# must contain exactly one app, its own manifest and the matching image stamp.
only_current_release() {
  local root="$1" output="$2"
  local -a apps manifests stamps images checks leftovers
  [[ -d "$output" && ! -L "$output" ]] || return 1
  apps=("$root"/UnfairPlay*.app(N))
  images=("$root"/UnfairPlay*.dmg(N))
  checks=("$root"/UnfairPlay*-SHA256SUMS.txt(N))
  manifests=("$output"/desktop-*.sha256(N))
  stamps=("$output"/image-*.release(N))
  # zsh **/ does not follow symlinked directories. Include dot staging areas.
  leftovers=("$output"/**/UnfairPlay*.app(ND) "$output"/**/UnfairPlay*.dmg(ND)
             "$output"/**/UnfairPlay*-SHA256SUMS.txt(ND)
             "$output"/*/**/desktop-*.sha256(ND) "$output"/*/**/image-*.release(ND)
             "$root"/.dmg-stage.*(ND) "$root"/.dmg-backup.*(ND)
             "$root"/desktop-*.sha256(N) "$root"/image-*.release(N)
             "$root"/desktop-*.sha256.tmp(N) "$root"/image-*.release.tmp(N)
             "$root"/.UnfairPlay*-SHA256SUMS.*(ND)
             "$output"/**/desktop-*.sha256.tmp(ND) "$output"/**/image-*.release.tmp(ND)
             "$output"/desk-previous.*(ND) "$output"/desk-stage.*(ND))
  (( $#leftovers == 0 && $#apps == 1 && $#images == 1 && $#checks == 1 && $#manifests == 1 && $#stamps == 1 )) || return 1
  [[ "$apps[1]" == "$root/$APP_NAME" && -d "$apps[1]" && ! -L "$apps[1]" &&
     "$images[1]" == "$root/$IMAGE_NAME" && -f "$images[1]" && ! -L "$images[1]" &&
     "$checks[1]" == "$root/$CHECK_NAME" && -f "$checks[1]" && ! -L "$checks[1]" &&
     "$manifests[1]" == "$output/$MANIFEST_NAME" && -f "$manifests[1]" && ! -L "$manifests[1]" &&
     "$stamps[1]" == "$output/$STAMP_NAME" && -f "$stamps[1]" && ! -L "$stamps[1]" ]]
}
APP_NAME=$DESK_APP:t
IMAGE_NAME=$DESK_IMAGE:t
CHECK_NAME="$DESK_IMAGE:t:r-SHA256SUMS.txt"
MANIFEST_NAME=$DESK_MANIFEST:t
STAMP_NAME=$DESK_IMAGE_STAMP:t
# Exercise the real publisher with disposable paths only. A name ending in
# .app, an orphan manifest or a symlink never establishes ownership.
(
  original="$DESK_APP"
  original_manifest="$DESK_MANIFEST"
  fixture="$scratch/publish"
  mkdir -p "$fixture/build" "$fixture/candidate.app"
  DESK_APP="$fixture/$APP_NAME"
  DESK_MANIFEST="$fixture/build/$MANIFEST_NAME"
  candidate="$fixture/candidate.app"
  reject_publish() {
    if desk_publish_app "$candidate" >"$scratch/attempt.log" 2>&1; then
      print -u2 "拒绝测试未通过  $1"
      exit 1
    fi
    [[ -d "$candidate" ]]
  }
  mkdir "$DESK_APP"
  print keep > "$DESK_APP/keep-me.txt"
  reject_publish "non-application"
  [[ "$(cat "$DESK_APP/keep-me.txt")" == keep ]]
  print bogus > "$DESK_MANIFEST"
  reject_publish "unknown folder with manifest"
  [[ "$(cat "$DESK_APP/keep-me.txt")" == keep && "$(cat "$DESK_MANIFEST")" == bogus ]]
  mv "$DESK_APP" "$fixture/held"
  reject_publish "orphan manifest"
  mv "$DESK_MANIFEST" "$fixture/held-list"
  print keep > "$DESK_APP"
  reject_publish "regular file"
  [[ "$(cat "$DESK_APP")" == keep ]]
  mv "$DESK_APP" "$fixture/file"
  for target in "$fixture/held" "$fixture/no-such-target"; do
    ln -s "$target" "$DESK_APP"
    reject_publish "app symlink"
    [[ -L "$DESK_APP" && "$(cat "$fixture/held/keep-me.txt")" == keep ]]
    unlink "$DESK_APP"
  done
  ln -s "$fixture/held-list" "$DESK_MANIFEST"
  reject_publish "manifest symlink"
  [[ -L "$DESK_MANIFEST" && "$(cat "$DESK_MANIFEST")" == bogus ]]
  unlink "$DESK_MANIFEST"
  print 'PASS  Unrecognized same-number targets, orphan manifests, files and links are preserved'
  if [[ -d "$original" ]]; then
    ditto "$original" "$candidate"
    desk_publish_app "$candidate" > "$scratch/first.log"
    cmp "$DESK_MANIFEST" "$original_manifest"
    old_id="$(stat -f '%d:%i' "$DESK_APP")"
    old_manifest="$(stat -f '%d:%i' "$DESK_MANIFEST")"
    ditto "$original" "$candidate"
    next_id="$(stat -f '%d:%i' "$candidate")"
    # A validation failure after installation must restore both original inodes.
    (
      functions[normal_verify]=$functions[desk_verify_app]
      desk_verify_app() {
        if [[ "$1" == "$DESK_APP" && "$(stat -f '%d:%i' "$1")" == "$next_id" ]]; then
          print attempted > "$fixture/injected"
          return 1
        fi
        normal_verify "$@"
      }
      reject_publish "post-install verification"
    )
    [[ -f "$fixture/injected" && "$(stat -f '%d:%i' "$DESK_APP")" == "$old_id" &&
       "$(stat -f '%d:%i' "$DESK_MANIFEST")" == "$old_manifest" && "$(stat -f '%d:%i' "$candidate")" == "$next_id" ]]
    cmp "$DESK_MANIFEST" "$original_manifest"
    print broken >> "$DESK_MANIFEST"
    reject_publish "changed original manifest"
    [[ "$(stat -f '%d:%i' "$DESK_APP")" == "$old_id" ]]
    cp "$original_manifest" "$DESK_MANIFEST"
    desk_publish_app "$candidate" > "$scratch/rebuild.log"
    [[ "$(stat -f '%d:%i' "$DESK_APP")" == "$next_id" && ! -e "$candidate" ]]
    cmp "$DESK_MANIFEST" "$original_manifest"
    backups=("$fixture/build"/desk-previous.*(N))
    (( $#backups == 0 ))
    print 'PASS  Verified rebuild, failure rollback, mismatched old manifest and backup retirement'
  fi
)
sample="$scratch/current"
mkdir -p "$sample/build" "$sample/$APP_NAME"
touch "$sample/build/$MANIFEST_NAME" "$sample/build/$STAMP_NAME" "$sample/$IMAGE_NAME" "$sample/$CHECK_NAME"
only_current_release "$sample" "$sample/build"
expect_leftover() {
  if only_current_release "$sample" "$sample/build"; then print -u2 "未拒绝 $1"; exit 1; fi
}
for obsolete in UnfairPlay-0.0.0-1.app build/desk-previous.test/UnfairPlay.app build/sub/.copy/UnfairPlay-1.app .dmg-stage.test .dmg-backup.test build/desk-stage.test; do
  mkdir -p "$sample/$obsolete"
  if [[ "$obsolete" == .dmg-backup.* ]]; then touch "$sample/$obsolete/$IMAGE_NAME" "$sample/$obsolete/$CHECK_NAME"; fi
  expect_leftover "$obsolete"
  mv "$sample/$obsolete" "$scratch/archive-$obsolete:t"
  if [[ "$obsolete" == build/desk-previous.* ]]; then rmdir "$sample/$obsolete:h"; fi
  only_current_release "$sample" "$sample/build"
done
for obsolete in build/desktop-0.0.0-1.sha256 build/image-0.0.0.release UnfairPlay-old.dmg UnfairPlay-old-SHA256SUMS.txt \
  desktop-1.6.6-89.sha256 image-1.6.5.release build/desktop-1.6.6-89.sha256.tmp build/sub/.copy/image-old.release.tmp \
  desktop-old.sha256.tmp image-old.release.tmp .UnfairPlay-1.6.6-SHA256SUMS.sample \
  build/sub/.copy/desktop-old.sha256 build/sub/image-old.release build/sub/UnfairPlay-old.dmg build/sub/UnfairPlay-old-SHA256SUMS.txt; do
  touch "$sample/$obsolete"
  expect_leftover "$obsolete"
  mv -f "$sample/$obsolete" "$scratch/$obsolete:t"
  only_current_release "$sample" "$sample/build"
done
for asset in "$APP_NAME" "$IMAGE_NAME" "$CHECK_NAME" "build/$MANIFEST_NAME" "build/$STAMP_NAME"; do
  mv "$sample/$asset" "$scratch/held"
  expect_leftover "missing $asset"
  ln -s "$scratch/held" "$sample/$asset"
  expect_leftover "symlink $asset"
  unlink "$sample/$asset"
  mv "$scratch/held" "$sample/$asset"
  only_current_release "$sample" "$sample/build"
done
print 'PASS  Old and missing images, checksum files, nested backups, staging remnants and symlinked targets rejected'
mv "$sample/build/$MANIFEST_NAME" "$sample/build/desktop-wrong.sha256"
if only_current_release "$sample" "$sample/build"; then exit 1; fi
print 'PASS  Release directory rejects leftover apps, manifests, image stamps and a mismatched sole manifest'
if [[ "${1:-}" == --current-only ]]; then
  only_current_release "$PWD/.." "$PWD/build" || { print -u2 '应用、镜像、校验文件、构建清单或暂存目录有残留或缺失。'; exit 1; }
  desk_image_is_synced "$DESK_IMAGE"
  print 'PASS  Only the current application and matching build and image records remain'
fi
plist="$PWD/Info.plist"
cd -- "$scratch"
image="test-fixture-$DESK_VERSION.dmg"
manifest="test-fixture-$DESK_VERSION-SHA256SUMS.txt"
if desk_image_checksum "$image" 2>/dev/null; then exit 1; fi
[[ ! -e "$manifest" ]]
print 'synthetic checksum fixture' > "$image"
desk_image_checksum "$image"
shasum -a 256 -c "$manifest"
print 'modified' >> "$image"
if shasum -a 256 -c "$manifest" >/dev/null 2>&1; then exit 1; fi
print 'PASS  Missing image, portable checksum and content mismatch'

mkdir -p staged release
print 'previous image' > "release/$image"
desk_image_checksum "$PWD/release/$image"
cp "release/$manifest" previous.sha256
print 'replacement image' > "staged/$image"
desk_image_checksum "$PWD/staged/$image"
print 'modified after checksum' >> "staged/$image"
if desk_publish_image "$PWD/staged/$image" "$PWD/release/$image" > publish.log 2>&1; then exit 1; fi
cmp previous.sha256 "release/$manifest"
[[ "$(cat "release/$image")" == 'previous image' ]]
desk_image_checksum "$PWD/staged/$image"

# Inject one failure when the replacement checksum is installed.
(
  injected=0
  mv() {
    if (( ! injected )) && [[ "$2" == "$PWD/staged/$manifest" ]]; then
      injected=1
      print 'Injected checksum move failure'
      return 1
    fi
    command mv "$@"
  }
  if desk_publish_image "$PWD/staged/$image" "$PWD/release/$image" > publish.log 2>&1; then exit 1; fi
)
grep -Fxq 'Injected checksum move failure' publish.log
cmp previous.sha256 "release/$manifest"
[[ "$(cat "release/$image")" == 'previous image' ]]
print 'replacement image' > "staged/$image"
desk_image_checksum "$PWD/staged/$image"
desk_publish_image "$PWD/staged/$image" "$PWD/release/$image"
(cd release && shasum -a 256 -c "$manifest")
[[ "$(cat "release/$image")" == 'replacement image' ]]
print 'PASS  Replacement validation, rollback and final checksum'

# Exercise --check's status branch even on a source-only checkout.
DESK_IMAGE_STAMP="$scratch/image.release"
DESK_MANIFEST="$scratch/desktop.sha256"
candidate="$scratch/release/$image"
app="$scratch/fixture.app"
mkdir -p "$app/Contents/"{MacOS,Resources/Tools,_CodeSignature}
cp "$plist" "$app/Contents/Info.plist"
print 'first app contents' > "$app/Contents/MacOS/UnfairPlayDesk"
print 'test worker' > "$app/Contents/Resources/Tools/worker"
print 'test resources' > "$app/Contents/_CodeSignature/CodeResources"
desk_bundle_manifest "$app" > "$DESK_MANIFEST"
synced="状态  现有镜像已同步为 $DESK_VERSION ($DESK_BUILD)"
stale="状态  现有镜像尚未同步至 $DESK_VERSION ($DESK_BUILD)，发布前请运行 ./package-dmg.sh"
print -r -- "$DESK_RELEASE  $(shasum -a 256 "$candidate" | cut -d ' ' -f 1)" > "$DESK_IMAGE_STAMP"
[[ "$(desk_image_status "$candidate")" == "$stale" ]]
desk_image_identity "$candidate" "$DESK_MANIFEST" > "$DESK_IMAGE_STAMP"
[[ "$(desk_image_status "$candidate")" == "$synced" ]]
(DESK_MANIFEST="$scratch/absent"; [[ "$(desk_image_status "$candidate")" == "$stale" ]])
print 'rebuilt app contents' > "$app/Contents/MacOS/UnfairPlayDesk"
desk_bundle_manifest "$app" > "$DESK_MANIFEST"
[[ "$(desk_image_status "$candidate")" == "$stale" ]]
print 'rebuilt image' > "$candidate"
desk_image_checksum "$candidate"
desk_image_identity "$candidate" "$DESK_MANIFEST" > "$DESK_IMAGE_STAMP"
[[ "$(desk_image_status "$candidate")" == "$synced" ]]
desk_image_is_synced "$candidate"

# Unrelated valid checksum entry (e.g. README.md) or multi-entry manifest must NOT be accepted as synced.
print 'readme fixture' > "$scratch/release/README.md"
(cd "$scratch/release" && shasum -a 256 -- README.md > "$manifest")
(cd "$scratch/release" && shasum -a 256 -c "$manifest" >/dev/null)
[[ "$(desk_image_status "$candidate")" == "$stale" ]]
if desk_image_is_synced "$candidate"; then exit 1; fi

# Two valid lines (DMG + README.md) WITH trailing newline must be rejected.
desk_image_checksum "$candidate"
(cd "$scratch/release" && shasum -a 256 -- README.md >> "$manifest")
[[ "$(desk_image_status "$candidate")" == "$stale" ]]
if desk_image_is_synced "$candidate"; then exit 1; fi

# Second valid record WITHOUT trailing newline (wc -l == 1 edge case) must also be rejected.
desk_image_checksum "$candidate"
readme_line="$(cd "$scratch/release" && shasum -a 256 -- README.md)"
printf '%s' "$readme_line" >> "$scratch/release/$manifest"
[[ "$(desk_image_status "$candidate")" == "$stale" ]]
if desk_image_is_synced "$candidate"; then exit 1; fi

# Arbitrary non-record trailing text without newline and missing trailing newline on single record must also be rejected.
desk_image_checksum "$candidate"
printf 'extra-trailing-text' >> "$scratch/release/$manifest"
[[ "$(desk_image_status "$candidate")" == "$stale" ]]
if desk_image_is_synced "$candidate"; then exit 1; fi

dmg_line="$(cd "$scratch/release" && shasum -a 256 -- "${candidate:t}")"
printf '%s' "$dmg_line" > "$scratch/release/$manifest"
[[ "$(desk_image_status "$candidate")" == "$stale" ]]
if desk_image_is_synced "$candidate"; then exit 1; fi

# Verify documented per-key defaults delete cleanup command removes both current and legacy device keys.
defaults_plist="$scratch/test-device-prefs.plist"
for key in airfairSyncedDeviceTokens_v1_i4 airfairSyncedDeviceTokens_v1_3u airfairSyncedDeviceUDIDs_i4 airfairSyncedDeviceUDIDs; do
  defaults write "$defaults_plist" "$key" -array "sample-$key"
  [[ "$(plutil -extract "$key.0" raw "$defaults_plist")" == "sample-$key" ]]
done
for key in airfairSyncedDeviceTokens_v1_i4 airfairSyncedDeviceTokens_v1_3u airfairSyncedDeviceUDIDs_i4 airfairSyncedDeviceUDIDs; do
  defaults delete "$defaults_plist" "$key" 2>/dev/null || true
done
for key in airfairSyncedDeviceTokens_v1_i4 airfairSyncedDeviceTokens_v1_3u airfairSyncedDeviceUDIDs_i4 airfairSyncedDeviceUDIDs; do
  if defaults read "$defaults_plist" "$key" >/dev/null 2>&1; then exit 1; fi
  if [[ -f "$defaults_plist" ]] && plutil -extract "$key" xml1 -o - "$defaults_plist" >/dev/null 2>&1; then exit 1; fi
done

# Broken checksum manifest must be rejected.
print '0000000000000000000000000000000000000000000000000000000000000000  '"${candidate:t}" > "$scratch/release/$manifest"
[[ "$(desk_image_status "$candidate")" == "$stale" ]]
if desk_image_is_synced "$candidate"; then exit 1; fi

# Missing DMG must be rejected.
missing_status="状态  尚未生成镜像，运行 ./package-dmg.sh 可打包 $DESK_VERSION ($DESK_BUILD)"
[[ "$(desk_image_status "$scratch/release/nonexistent.dmg")" == "$missing_status" ]]
if desk_image_is_synced "$scratch/release/nonexistent.dmg"; then exit 1; fi

# Restore valid single-entry DMG checksum and confirm changed image is rejected.
desk_image_checksum "$candidate"
[[ "$(desk_image_status "$candidate")" == "$synced" ]]
desk_image_is_synced "$candidate"
print 'changed again' >> "$candidate"
desk_image_checksum "$candidate"
[[ "$(desk_image_status "$candidate")" == "$stale" ]]
if desk_image_is_synced "$candidate"; then exit 1; fi
print 'PASS  05 Legacy stamp, same-number rebuild, single-target checksum validation and changed image'
