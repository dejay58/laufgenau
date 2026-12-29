#!/usr/bin/env bash
# Installiert XcodeGen ohne Homebrew. Das offizielle Archiv ist universal
# (x86_64 und arm64); Version und SHA-256 sind bewusst fixiert.
set -euo pipefail

VERSION="2.49.1"
SHA256="85a9fc411a8d0c1679093b9cd56f6cc4d6b360758eb8a0819cc730e10730f63b"
URL="https://github.com/yonaskolb/XcodeGen/releases/download/${VERSION}/xcodegen.zip"
TOOL_ROOT="${RUNNER_TEMP:-/tmp}/runningmaps-xcodegen"
BIN_DIR="${TOOL_ROOT}/xcodegen/bin"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

curl --silent --show-error --location --fail --retry 3 \
  --output "${TMP_DIR}/xcodegen.zip" "${URL}"
echo "${SHA256}  ${TMP_DIR}/xcodegen.zip" | shasum -a 256 -c -
unzip -q "${TMP_DIR}/xcodegen.zip" -d "${TMP_DIR}"

rm -rf "${TOOL_ROOT}"
mkdir -p "${TOOL_ROOT}"
mv "${TMP_DIR}/xcodegen" "${TOOL_ROOT}/xcodegen"

if [[ -n "${GITHUB_PATH:-}" ]]; then
  echo "${BIN_DIR}" >> "${GITHUB_PATH}"
fi

"${BIN_DIR}/xcodegen" --version
