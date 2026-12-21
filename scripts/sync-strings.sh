#!/bin/bash
# Adds the localizable strings found in the code to Support/Localizable.xcstrings and marks
# the ones no longer used as stale. Run after changing UI text, then translate what it lists.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CATALOG="$ROOT/Support/Localizable.xcstrings"
OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT

if ! swift build --package-path "$ROOT" --scratch-path "$ROOT/.build/strings" \
  -Xswiftc -emit-localized-strings -Xswiftc -emit-localized-strings-path -Xswiftc "$OUT" >"$OUT/build.log" 2>&1; then
  grep -E 'error' "$OUT/build.log" || tail -20 "$OUT/build.log"
  exit 1
fi
xcrun xcstringstool sync "$CATALOG" --stringsdata "$OUT"/*.stringsdata

python3 -I - "$CATALOG" <<'EOF'
import json, sys
strings = json.load(open(sys.argv[1], encoding="utf-8"))["strings"]
todo = [k for k, v in strings.items()
        if v.get("extractionState") != "stale"
        and not all(lang in v.get("localizations", {}) for lang in ("ja", "zh-Hans", "zh-Hant"))]
stale = [k for k, v in strings.items() if v.get("extractionState") == "stale"]
for k in todo:
    print("needs translation:", repr(k))
for k in stale:
    print("no longer used:", repr(k))
print(f"{len(strings)} keys, {len(todo)} to translate, {len(stale)} stale")
EOF
