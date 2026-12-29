#!/usr/bin/env bash
# Bereitet das gepinnte FTPS-Paket für die vorhandene Swift-5-Projekt-Toolchain
# vor. Der Third-Party-Quellcode bleibt ein CI-Artefakt und wird nicht committet.
set -euo pipefail

COMMIT="a8f771fd39decdc5061cb81e5ee00a8e3b6c787a"
TARGET="ios/Packages/FTPClientSwift"
rm -rf "${TARGET}"
git clone --quiet --no-checkout https://github.com/fmalekpour/FTPClientSwift.git "${TARGET}"
git -C "${TARGET}" checkout --quiet "${COMMIT}"
rm -rf "${TARGET}/.git"

python3 - "${TARGET}/Package.swift" <<'PY'
from pathlib import Path
import sys
path = Path(sys.argv[1])
lines = path.read_text(encoding="utf-8").splitlines()
if not lines or not lines[0].startswith("// swift-tools-version:"):
    raise SystemExit("Unexpected FTPClientSwift manifest")
lines[0] = "// swift-tools-version:5.9"
lines = [line for line in lines if "ApproachableConcurrency" not in line]
path.write_text("\n".join(lines) + "\n", encoding="utf-8")
PY

printf 'FTPClientSwift prepared at %s (commit %s)\n' "${TARGET}" "${COMMIT}"
