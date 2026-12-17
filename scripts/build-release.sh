#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
DIST_DIR="${ROOT_DIR}/dist"
ZIG_BIN="${ZIG_BIN:-zig}"
OPTIMIZE="${OPTIMIZE:-ReleaseSafe}"
BINARIES=(zconnect zasr ztranscribe)

detect_macos_target() {
  local arch
  arch="$(uname -m)"
  case "${arch}" in
    arm64|aarch64) echo "aarch64-macos" ;;
    x86_64|amd64)  echo "x86_64-macos" ;;
    *)             echo "aarch64-macos" ;;
  esac
}

sha256_file() {
  local file="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "${file}"
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "${file}"
  else
    echo "error: neither sha256sum nor shasum found" >&2
    return 1
  fi
}

human_size() {
  local file="$1"
  local bytes
  if stat -f%z "${file}" >/dev/null 2>&1; then
    bytes="$(stat -f%z "${file}")"
  else
    bytes="$(stat -c%s "${file}")"
  fi
  awk -v b="${bytes}" 'BEGIN {
    if (b >= 1048576) printf "%.2f MiB (%d B)", b / 1048576, b;
    else if (b >= 1024) printf "%.1f KiB (%d B)", b / 1024, b;
    else printf "%d B", b;
  }'
}

if ! command -v "${ZIG_BIN}" >/dev/null 2>&1; then
  echo "error: zig compiler not found (ZIG_BIN=${ZIG_BIN})" >&2
  exit 1
fi

MACOS_TARGET="$(detect_macos_target)"
if [[ -n "${TARGETS:-}" ]]; then
  read -r -a TARGET_LIST <<< "${TARGETS}"
else
  TARGET_LIST=("aarch64-linux-musl" "x86_64-linux-musl" "${MACOS_TARGET}")
fi

mkdir -p "${DIST_DIR}"

echo "Building zconnect release binaries (optimize=${OPTIMIZE}, zig=$("${ZIG_BIN}" version))"

for target in "${TARGET_LIST[@]}"; do
  out_dir="${DIST_DIR}/${target}"
  stage_dir="${DIST_DIR}/.${target}.stage"

  rm -rf "${out_dir}" "${stage_dir}"
  mkdir -p "${out_dir}"

  echo ""
  echo "==> Target: ${target}"
  (
    cd "${ROOT_DIR}"
    "${ZIG_BIN}" build \
      "-Dtarget=${target}" \
      "-Doptimize=${OPTIMIZE}" \
      -Dstrip=true \
      --prefix "${stage_dir}"
  )

  for bin in "${BINARIES[@]}"; do
    src_bin="${stage_dir}/bin/${bin}"
    if [[ ! -f "${src_bin}" ]]; then
      echo "error: expected binary missing: ${src_bin}" >&2
      rm -rf "${stage_dir}"
      exit 1
    fi
    mv "${src_bin}" "${out_dir}/${bin}"
    chmod 0755 "${out_dir}/${bin}"
  done
  rm -rf "${stage_dir}"

  (
    cd "${out_dir}"
    : > SHA256SUMS
    for bin in "${BINARIES[@]}"; do
      printf "  %-14s %-22s %s\n" "${bin}" "$(human_size "${bin}")" "$(sha256_file "${bin}")"
      sha256_file "${bin}" >> SHA256SUMS
    done
  )
done

echo ""
echo "Release artifacts written to ${DIST_DIR}/"
