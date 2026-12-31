#!/bin/zsh
set -eu
umask 022
cd -- "${0:A:h}"
source ./build-config.sh
check_only=0
while (( $# > 0 )); do
  case "$1" in
    --check|--strict)
      check_only=1
      shift
      ;;
    --*)
      print -u2 '用法为 package-dmg.sh [--check [--strict]] [应用路径]'
      exit 2
      ;;
    *)
      break
      ;;
  esac
done
if (( $# > 1 )); then
  print -u2 '用法为 package-dmg.sh [--check [--strict]] [应用路径]'
  exit 2
fi
APP="${1:-$DESK_APP}"
desk_verify_app "$APP"
OUTPUT="$DESK_IMAGE"
if (( check_only )); then
  print -r -- "清单  ${DESK_MANIFEST:A}"
  print -r -- "镜像  ${OUTPUT:A}"
  desk_image_status "$OUTPUT"
  desk_image_is_synced "$OUTPUT" || exit 1
  exit 0
fi
zmodload zsh/system
lock="$PWD/build/package-dmg.lock"
: >> "$lock"
zsystem flock -t 0.1 "$lock" || { print -u2 '另一个打包任务正在运行。'; exit 1; }
# Stage the final files on the same volume as the existing release.
STAGE="$(mktemp -d "${OUTPUT:h}/.dmg-stage.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
payload="$STAGE/payload"
candidate="$STAGE/${OUTPUT:t}"
mkdir "$payload"
ditto "$APP" "$payload/UnfairPlay.app"
chmod -R u=rwX,go=rX "$payload/UnfairPlay.app"
desk_verify_app "$payload/UnfairPlay.app"
# Pin the staged app, even if another build replaces the live manifest mid-package.
desk_bundle_manifest "$payload/UnfairPlay.app" > "$STAGE/desktop.sha256"
cmp -s "$STAGE/desktop.sha256" "$DESK_MANIFEST" || { print -u2 '打包期间构建清单已变化。'; exit 1; }
ln -s /Applications "$payload/Applications"
hdiutil create -volname UnfairPlay -srcfolder "$payload" -fs HFS+ -format UDZO "$candidate"
hdiutil verify "$candidate"
desk_image_checksum "$candidate"
desk_image_identity "$candidate" "$STAGE/desktop.sha256" > "$STAGE/image.release"
desk_publish_image "$candidate" "$OUTPUT"
mv -f "$STAGE/image.release" "$DESK_IMAGE_STAMP"
print "已生成：$OUTPUT ($DESK_RELEASE)"
