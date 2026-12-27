# Sourced by cef-build.sh with errexit and pipefail. Stream so the runner
# never needs room for both the split pieces and a combined archive.
tar_cmd() {
  if command -v gtar >/dev/null; then gtar "$@"; else tar "$@"; fi
}

sha256() {
  if command -v shasum >/dev/null; then shasum -a 256 "$@"; else sha256sum "$@"; fi
}

pack_checkpoint() {
  local output="$1" tree="$2"
  shift 2
  tar_cmd -C "$(dirname "$tree")" "$@" -cf - "$(basename "$tree")" |
    zstd -q -T0 -10 --long=27 -c |
    split -b 1024m - "$output/cef.tar.zst.part-"
  (cd "$output" && sha256 cef.tar.zst.part-* > SHA256SUMS)
}

unpack_checkpoint() {
  local input="$1" dest="$2"
  (cd "$input" && sha256 -c SHA256SUMS) || return 1
  cat "$input"/cef.tar.zst.part-* | zstd -d -q --long=27 -c | tar_cmd -C "$dest" -xf - || return 1
  rm "$input"/cef.tar.zst.part-*
}
