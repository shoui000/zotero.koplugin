#!/usr/bin/env bash
# Build an installable KOReader plugin archive.
#
# Usage: scripts/package.sh [version]
#
# Produces dist/zotero.koplugin-<version>.zip containing a single
# "zotero.koplugin/" folder. Extract it and copy that folder to
# <KOReader>/plugins/ on the device.
#
# The version defaults to the output of `git describe`.
set -euo pipefail

PLUGIN_NAME="zotero.koplugin"
FILES=(_meta.lua main.lua zoteroapi.lua LICENSE README.md)

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"

version="${1:-$(git describe --tags --always --dirty 2>/dev/null || echo dev)}"
version="${version#refs/tags/}"

dist="$root/dist"
staging="$(mktemp -d)"
trap 'rm -rf "$staging"' EXIT

mkdir -p "$staging/$PLUGIN_NAME" "$dist"
for f in "${FILES[@]}"; do
    cp "$f" "$staging/$PLUGIN_NAME/"
done

archive="$dist/$PLUGIN_NAME-$version.zip"
rm -f "$archive"
(cd "$staging" && zip -qr "$archive" "$PLUGIN_NAME")

echo "$archive"
