#!/usr/bin/env bash
# Größenwächter: Projektbudget 125 MB (lokales Gedächtnis §6)
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SIZE=$(du -sm "$ROOT" | cut -f1)
echo "Projektgroesse: ${SIZE} MB (Budget: 125 MB)"
if [ "$SIZE" -ge 125 ]; then echo "ROT: Budget ueberschritten -> aufraeumen/FTP-Auslagerung (lokales Gedächtnis §6)"; exit 1;
elif [ "$SIZE" -ge 100 ]; then echo "GELB: Warnstufe -> ungenutzte Artefakte loeschen";
else echo "GRUEN: ok"; fi
