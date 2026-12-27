#!/usr/bin/env bash
set -euo pipefail
source scripts/checkpoint.sh
temp=$(mktemp -d)
trap 'rm -rf "$temp"' EXIT
mkdir -p "$temp"/{chunks,restored,cef/out}
echo 'resumable' > "$temp/cef/out/obj"
ln -s out/obj "$temp/cef/link"
pack_checkpoint "$temp/chunks" "$temp/cef"
part="$temp/chunks/cef.tar.zst.part-aa"
cp "$part" "$temp/original"
echo bad >> "$part"
if unpack_checkpoint "$temp/chunks" "$temp/restored" 2>/dev/null; then exit 1; fi
test ! -e "$temp/restored/cef"
mv "$temp/original" "$part"
unpack_checkpoint "$temp/chunks" "$temp/restored"
test -L "$temp/restored/cef/link"
cmp "$temp/restored/cef/link" "$temp/cef/out/obj"
echo "PASS checkpoint round trip and corruption rejection"
