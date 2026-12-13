#!/bin/bash
# Turn the counts of a coverage run into .gcov files for the project's own
# sources, in DIR/gcov, and into DIR/codecov.json for Codecov.
set -eu
cd "$(dirname "$0")/.."
dir=$1
out=$dir/gcov
rm -rf "$out"
mkdir -p "$out"

# gcov writes into the current directory and reads sources relative to it.
gcov -p -o "$dir" "$dir"/munagi.c "$dir"/schemafile.o "$dir"/db.o >/dev/null
mv ./*.gcov "$out"/

# Keep only munagi's sources; drop Spinel's runtime and bundled libraries.
for f in "$out"/*.gcov; do
  src=$(sed -n '1s/^ *-: *0:Source://p' "$f")
  case $src in
    lib/munagi/*.rb | munagi.rb | ext/*.c) ;;
    *) rm -f "$f" ;;
  esac
done

# Codecov's own JSON format. Codecov misreads .gcov files in which GCC lists
# a line again for each function on it, as it does for Spinel's blocks.
# The first count of a line is its total; "1*" marks a line with blocks
# that did not run, and ##### a line that did not run.
awk '
  FNR == 1 {
    if (file != "") printf "%s}", (first ? "" : "\n    ")
    file = $0
    sub(/^ *-: *0:Source:/, "", file)
    printf "%s\n    \"%s\": {", (nfiles++ ? "," : ""), file
    first = 1
    split("", seen)
    next
  }
  {
    count = $0
    sub(/:.*/, "", count)
    gsub(/[ *]/, "", count)
    line = $0
    sub(/^[^:]*: */, "", line)
    sub(/:.*/, "", line)
    if (count == "-" || line !~ /^[0-9]+$/ || line in seen) next
    if (count == "#####" || count == "=====") count = 0
    if (count !~ /^[0-9]+$/) next
    seen[line] = 1
    printf "%s\n      \"%s\": %d", (first ? "" : ","), line, count
    first = 0
  }
  END {
    if (file != "") printf "\n    }"
    print ""
  }
' "$out"/*.gcov | { printf '{\n  "coverage": {'; cat; printf '  }\n}\n'; } >"$dir/codecov.json"
ls "$out"
