#!/usr/bin/env bash
# Führt einen Build-Befehl aus und gibt bei einem Fehler die relevanten
# Compiler-/Netzwerkzeilen als GitHub-Annotations aus. Für Jobs ohne Secrets.
set -uo pipefail

if [[ $# -lt 2 ]]; then
  echo "Usage: $0 LOG_FILE COMMAND [ARG...]" >&2
  exit 2
fi
LOG_FILE="$1"
shift

set +e
"$@" >"${LOG_FILE}" 2>&1
STATUS=$?
set -e

if [[ ${STATUS} -eq 0 ]]; then
  tail -n 30 "${LOG_FILE}"
  exit 0
fi

python3 - "${LOG_FILE}" <<'PY' || true
import sys
path = sys.argv[1]
with open(path, encoding="utf-8", errors="replace") as handle:
    lines = [line.rstrip() for line in handle]
needles = ("error:", "failed", "Failed", "FAILED")
selected_indexes = [
    index for index, line in enumerate(lines)
    if any(needle in line for needle in needles)
]
if not selected_indexes:
    selected_indexes = list(range(max(0, len(lines) - 40), len(lines)))
# Kontext verhindert, dass eine Compilerquelle ohne die eigentliche
# Fehlermeldung übrig bleibt. Dateinamen wie FTPError.swift erzeugen dagegen
# kein Rauschen mehr.
selected = set()
for index in selected_indexes:
    selected.update(range(max(0, index - 2), min(len(lines), index + 3)))
for index in sorted(selected)[-120:]:
    line = lines[index]
    # GitHub workflow commands: percent and carriage return must be escaped.
    line = line.replace("%", "%25").replace("\r", "%0D")[:1000]
    print("::error::" + line)
PY

echo "::error::Build-Befehl fehlgeschlagen (Exit ${STATUS}); relevante Ausgabe oben annotiert."
exit "${STATUS}"
