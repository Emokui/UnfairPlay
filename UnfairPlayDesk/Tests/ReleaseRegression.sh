#!/bin/zsh
set -eu
cd -- "${0:A:h:h}"
source ./build-config.sh
scratch="$(mktemp -d "$PWD/build/check-release.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
for name in search-and-download account-and-model decrypt-and-verify; do
  file="docs/screenshots/$name.png"
  grep -Fq "$file" ../README.md
  [[ -s "../$file" ]]
  sips -g format "../$file" | grep -q 'format: png'
done
print 'PASS  README screenshots'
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
