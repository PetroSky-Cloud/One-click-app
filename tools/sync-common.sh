#!/bin/bash
# Copy lib/common.sh into every installer, between the "# >>> oca-common" and "# <<< oca-common" lines.
# Run after every change to lib/common.sh:  bash tools/sync-common.sh
cd "$(dirname "$0")/.." || exit 1
for f in *.sh; do
    grep -q '^# >>> oca-common' "$f" || continue
    awk -v lib=lib/common.sh '
        /^# >>> oca-common/ { while ((getline line < lib) > 0) print line; close(lib); skip = 1; next }
        /^# <<< oca-common/ { skip = 0; next }
        !skip { print }
    ' "$f" > "$f.tmp" && cat "$f.tmp" > "$f"
    rm -f "$f.tmp"
done
