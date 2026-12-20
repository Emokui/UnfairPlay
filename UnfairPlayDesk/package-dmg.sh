#!/bin/zsh
set -eu
umask 022
cd -- "${0:A:h}"
source ./build-config.sh
APP="${1:-$DESK_APP}"
desk_verify_app "$APP"
VERSION="$DESK_VERSION"
OUTPUT="${PWD:h}/UnfairPlay-${VERSION}.dmg"
STAGE="$(mktemp -d "$PWD/build/dmg-stage.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
codesign --verify --deep --strict "$APP"
ditto "$APP" "$STAGE/UnfairPlay.app"
chmod -R u=rwX,go=rX "$STAGE/UnfairPlay.app"
desk_verify_app "$STAGE/UnfairPlay.app"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname UnfairPlay -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$OUTPUT"
hdiutil verify "$OUTPUT"
desk_image_checksum "$OUTPUT"
print "已生成：$OUTPUT"
