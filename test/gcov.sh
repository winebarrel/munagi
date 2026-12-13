#!/bin/bash
# Turn the counts of a coverage run into .gcov files for the project's own
# sources, in DIR/gcov.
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
ls "$out"
