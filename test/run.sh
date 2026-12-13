#!/bin/bash
# Integration tests. Set the URL of each database to test; the database in
# the URL is dropped and recreated. psql and mysql must be in PATH.
#
#   MUNAGI_TEST_PG_URL=postgres://postgres:pass@127.0.0.1:5432/munagi_test
#   MUNAGI_TEST_MYSQL_URL=mysql2://root:pass@127.0.0.1:3306/munagi_test
set -eu
cd "$(dirname "$0")/.."

M=${MUNAGI:-./munagi}
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
failed=0

check() {
  if [ "$2" = "$3" ]; then
    echo "ok - $ADAPTER: $1"
  else
    echo "not ok - $ADAPTER: $1"
    echo "  expected: $3"
    echo "  actual:   $2"
    failed=1
  fi
}

last_line() {
  "$@" | tail -n 1
}

# mysql2://user:pass@host:port/db -> mysql client arguments in MYSQL_ARGS
mysql_args() {
  local rest=${1#*://}
  local cred=${rest%%@*}
  local hostport=${rest#*@}
  hostport=${hostport%%/*}
  MYSQL_ARGS=("-u${cred%%:*}" "-p${cred#*:}" "-h${hostport%%:*}" "-P${hostport#*:}")
}

reset_db() {
  local db=${URL##*/}
  if [ "$ADAPTER" = postgresql ]; then
    psql -q "${URL%/*}/postgres" -c "DROP DATABASE IF EXISTS \"$db\"" -c "CREATE DATABASE \"$db\"" 2>/dev/null
  else
    mysql_args "$URL"
    mysql "${MYSQL_ARGS[@]}" -e "DROP DATABASE IF EXISTS \`$db\`; CREATE DATABASE \`$db\`" 2>/dev/null
  fi
}

load_sql() {
  if [ "$ADAPTER" = postgresql ]; then
    psql -q "$URL" -f "$1" >/dev/null 2>&1
  else
    mysql_args "$URL"
    mysql "${MYSQL_ARGS[@]}" "${URL##*/}" <"$1" 2>/dev/null
  fi
}

run_tests() {
  local dir=test/fixtures/$ADAPTER

  for f in basic.schema changed.schema rails_schema.rb; do
    reset_db
    "$M" apply -c "$URL" -f "$dir/$f" --drop-table >/dev/null
    check "$f: apply is idempotent" "$(last_line "$M" apply -c "$URL" -f "$dir/$f" --drop-table --dry-run)" "No change"
    "$M" export -c "$URL" -o "$TMP/exported" >/dev/null
    check "$f: export round-trips" "$(last_line "$M" apply -c "$URL" -f "$TMP/exported" --dry-run)" "No change"
  done

  reset_db
  "$M" apply -c "$URL" -f "$dir/basic.schema" >/dev/null
  "$M" apply -c "$URL" -f "$dir/changed.schema" --drop-table >/dev/null
  check "basic -> changed" "$(last_line "$M" apply -c "$URL" -f "$dir/changed.schema" --drop-table --dry-run)" "No change"
  set +e
  "$M" diff -c "$URL" "$dir/changed.schema" "$dir/basic.schema" >/dev/null
  check "diff exits 1 on difference" "$?" "1"
  "$M" diff -c "$URL" "$dir/basic.schema" "$dir/basic.schema" >/dev/null
  check "diff exits 0 without difference" "$?" "0"
  set -e

  reset_db
  "$M" apply -c "$URL" -f test/fixtures/rename_before.schema >/dev/null
  check "renames warn when both names exist" \
    "$("$M" apply -c "$URL" -f test/fixtures/rename_after.schema 2>&1 >/dev/null | grep -c "the rename is skipped")" "2"
  check "renamed tables and columns are kept" \
    "$(last_line "$M" apply -c "$URL" -f test/fixtures/rename_after.schema --dry-run 2>/dev/null)" "No change"

  reset_db
  "$M" apply -c "$URL" -f test/fixtures/pk_before.schema >/dev/null
  check "primary keys are kept without --allow-pk-change" \
    "$(last_line "$M" apply -c "$URL" -f test/fixtures/pk_after.schema --dry-run 2>/dev/null)" "No change"
  "$M" apply -c "$URL" -f test/fixtures/pk_after.schema --allow-pk-change >/dev/null
  check "primary keys change with --allow-pk-change" \
    "$(last_line "$M" apply -c "$URL" -f test/fixtures/pk_after.schema --allow-pk-change --dry-run)" "No change"

  reset_db
  load_sql "$dir/tables.sql"
  "$M" export -c "$URL" -o "$TMP/tables" >/dev/null
  check "existing tables round-trip" "$(last_line "$M" apply -c "$URL" -f "$TMP/tables" --dry-run)" "No change"
  rm -rf "$TMP/split"
  mkdir -p "$TMP/split"
  "$M" export -c "$URL" --split -o "$TMP/split/Schemafile" >/dev/null
  check "split export round-trips" "$(last_line "$M" apply -c "$URL" -f "$TMP/split/Schemafile" --dry-run)" "No change"
}

# Schemafile errors are reported before connecting, so these need no server.
error_of() {
  printf '%b' "$1" >"$TMP/bad.schema"
  "$M" apply -c "${2:-postgres://127.0.0.1:1/none}" -f "$TMP/bad.schema" 2>&1 >/dev/null | head -n 1
}

ADAPTER=dsl
check "procedural code is rejected" "$(error_of 'create_table "a" do |t|\nend\n[1].each { |i| foo }\n')" \
  "[ERROR] $TMP/bad.schema:3: unsupported syntax: \`each\`"
check "local variables are rejected" "$(error_of 'x = "a"\n')" \
  "[ERROR] $TMP/bad.schema:1: unsupported syntax: local variable write"
check "unknown column types are rejected" "$(error_of 'create_table "a" do |t|\n  t.strin "x"\nend\n')" \
  "[ERROR] $TMP/bad.schema:2: unsupported syntax: \`strin\`"
check "option values are checked" "$(error_of 'create_table "a" do |t|\n  t.string "x", null: 1\nend\n')" \
  "[ERROR] $TMP/bad.schema:2: \`null\` must be true or false"
check "execute conditions are rejected" "$(error_of 'execute("SELECT 1") { |c| true }\n')" \
  "[ERROR] $TMP/bad.schema:1: execute with a condition block is not supported"
check "syntax errors are reported" "$(error_of 'create_table "a" do |t\n')" \
  "[ERROR] $TMP/bad.schema: line 2: syntax error: expected the block parameters to end with \`|\`"
check "duplicate columns are rejected" "$(error_of 'create_table "a" do |t|\n  t.string "x"\n  t.text "x"\nend\n')" \
  "[ERROR] $TMP/bad.schema:3: column \`x\` of \`a\` is already defined"
check "duplicate constraints are rejected" "$(error_of 'create_table "a" do |t|\n  t.check_constraint "x > 0", name: "c"\n  t.check_constraint "x > 1", name: "c"\nend\n')" \
  "[ERROR] constraint \`c\` of \`a\` is already defined"
check "enums are PostgreSQL only" "$(error_of 'create_enum "mood", ["sad", "ok"]\n' mysql2://127.0.0.1:1/none)" \
  "[ERROR] $TMP/bad.schema:1: enum types are not supported on mysql; use t.column \"name\", \"enum(...)\""
check "unique constraints are PostgreSQL only" "$(error_of 'create_table "a" do |t|\n  t.unique_constraint ["x"]\nend\n' mysql2://127.0.0.1:1/none)" \
  "[ERROR] $TMP/bad.schema:2: unique constraints are not supported on mysql; use a unique index"
check "materialized views are PostgreSQL only" "$(error_of 'create_view "v", materialized: true, sql_definition: "SELECT 1"\n' mysql2://127.0.0.1:1/none)" \
  "[ERROR] $TMP/bad.schema:1: materialized views are not supported on mysql"
check "create_partition is PostgreSQL only" "$(error_of 'create_partition "p", partition_of: "t", default: true\n' mysql2://127.0.0.1:1/none)" \
  "[ERROR] $TMP/bad.schema:1: create_partition is not supported on mysql; give the partitions in options: \"PARTITION BY ...\""
check "unknown options are warned about" "$(error_of 'create_table "a", foo: 1 do |t|\nend\n')" \
  "[WARN] $TMP/bad.schema:1: option \`foo\` is not supported and ignored"

tested=0
if [ -n "${MUNAGI_TEST_PG_URL:-}" ]; then
  ADAPTER=postgresql URL=$MUNAGI_TEST_PG_URL run_tests
  tested=1
fi
if [ -n "${MUNAGI_TEST_MYSQL_URL:-}" ]; then
  ADAPTER=mysql URL=$MUNAGI_TEST_MYSQL_URL run_tests
  tested=1
fi
if [ $tested = 0 ]; then
  echo "set MUNAGI_TEST_PG_URL and/or MUNAGI_TEST_MYSQL_URL" >&2
  exit 1
fi

exit $failed
