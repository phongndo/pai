#!/bin/sh
# Run on each native CI runner using its release archive.
set -eu
temp=$(mktemp -d)
trap 'rm -rf "$temp"' EXIT
export PAI_NO_SETUP=1 PAI_INSTALL_DIR="$temp/bin with spaces" PAI_RELEASE_BASE_URL="file://$temp"
cp dist/*.tar.gz dist/SHA256SUMS "$temp/"
sh scripts/install.sh
"$PAI_INSTALL_DIR/pai" --version
cmp result/bin/pai "$PAI_INSTALL_DIR/pai"
for file in "$temp"/*.tar.gz; do printf broken >> "$file"; done
if sh scripts/install.sh >/dev/null 2>&1; then
  echo "corrupt archive was accepted" >&2
  exit 1
fi
cmp result/bin/pai "$PAI_INSTALL_DIR/pai"
