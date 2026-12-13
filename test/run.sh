#!/bin/sh
# Integration tests. Needs a PostgreSQL server: set MUNAGI_TEST_URL to a
# database URL whose database may be dropped and recreated, e.g.
#   MUNAGI_TEST_URL=postgres://postgres:pass@127.0.0.1:5432/munagi_test
set -eu
cd "$(dirname "$0")/.."

: "${MUNAGI_TEST_URL:?set MUNAGI_TEST_URL}"
URL=$MUNAGI_TEST_URL
ADMIN_URL=${URL%/*}/postgres
DB=${URL##*/}
M=./munagi
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
failed=0

reset_db() {
  psql -q "$ADMIN_URL" -c "DROP DATABASE IF EXISTS \"$DB\"" -c "CREATE DATABASE \"$DB\"" 2>/dev/null
}

check() {
  if [ "$2" = "$3" ]; then
    echo "ok - $1"
  else
    echo "not ok - $1"
    echo "  expected: $3"
    echo "  actual:   $2"
    failed=1
  fi
}

for f in basic changed rails_schema; do
  reset_db
  file=test/fixtures/$f.schema
  [ -f "$file" ] || file=test/fixtures/$f.rb
  $M apply -c "$URL" -f "$file" --drop-table >/dev/null
  check "$f: apply is idempotent" "$($M apply -c "$URL" -f "$file" --drop-table --dry-run | tail -n 1)" "No change"
  $M export -c "$URL" -o "$TMP/exported" >/dev/null
  check "$f: export round-trips" "$($M apply -c "$URL" -f "$TMP/exported" --dry-run | tail -n 1)" "No change"
done

reset_db
$M apply -c "$URL" -f test/fixtures/basic.schema >/dev/null
$M apply -c "$URL" -f test/fixtures/changed.schema --drop-table >/dev/null
check "basic -> changed" "$($M apply -c "$URL" -f test/fixtures/changed.schema --drop-table --dry-run | tail -n 1)" "No change"
set +e
$M diff test/fixtures/changed.schema test/fixtures/basic.schema >/dev/null
check "diff exits 1 on difference" "$?" "1"
$M diff test/fixtures/basic.schema test/fixtures/basic.schema >/dev/null
check "diff exits 0 without difference" "$?" "0"
set -e

reset_db
psql -q "$URL" -f test/fixtures/tables.sql >/dev/null 2>&1
$M export -c "$URL" -o "$TMP/tables" >/dev/null
check "existing tables round-trip" "$($M apply -c "$URL" -f "$TMP/tables" --dry-run | tail -n 1)" "No change"
mkdir -p "$TMP/split"
$M export -c "$URL" --split -o "$TMP/split/Schemafile" >/dev/null
check "split export round-trips" "$($M apply -c "$URL" -f "$TMP/split/Schemafile" --dry-run | tail -n 1)" "No change"

exit $failed
