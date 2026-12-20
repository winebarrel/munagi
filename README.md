# munagi

[![CI](https://github.com/winebarrel/munagi/actions/workflows/ci.yml/badge.svg)](https://github.com/winebarrel/munagi/actions/workflows/ci.yml)
[![codecov](https://codecov.io/gh/winebarrel/munagi/graph/badge.svg)](https://codecov.io/gh/winebarrel/munagi)
[![AI Generated](https://img.shields.io/badge/AI%20Generated-Claude-orange?logo=anthropic)](https://claude.com/product/claude-code)

munagi is a schema management tool for PostgreSQL and MySQL in the style of [Ridgepole](https://github.com/ridgepole/ridgepole). It is compiled to a native binary with [Spinel](https://github.com/matz/spinel), so it needs neither Ruby nor Rails at run time.

The Schemafile uses the Rails schema DSL. munagi reads it with prism and evaluates only declarations, so it cannot run arbitrary Ruby: no variables, loops or method definitions.

![demo](https://github.com/user-attachments/assets/976d4ad0-ebd3-4d81-8590-c168e726311a)

## Install

Download the archive for your platform from [Releases](https://github.com/winebarrel/munagi/releases). There are builds for Linux on amd64 and arm64 (glibc 2.34 or later) and for macOS on arm64 (13 or later).

The archives, `checksums.txt` and the binary in each archive have GitHub attestations, which `gh` checks:

```sh
gh attestation verify munagi_0.3.2_linux_amd64.tar.gz -R winebarrel/munagi
```

The macOS binary is not notarized, so macOS blocks it if the archive was downloaded with a browser. Remove the quarantine attribute to run it:

```sh
xattr -d com.apple.quarantine munagi
```

The demo image bundles PostgreSQL and a sample Schemafile:

```sh
docker run --rm -it ghcr.io/winebarrel/munagi-demo
```

## Usage

```sh
munagi export -c database.yml -o Schemafile
munagi apply -c database.yml -f Schemafile --dry-run
munagi apply -c database.yml -f Schemafile
```

`-c` takes a database.yml style file, an inline YAML string, a URL (`postgres://`, `mysql2://` or `trilogy://`) or a libpq keyword string. The `adapter` of a YAML config chooses the database: `postgresql`, `mysql2` or `trilogy`. In a YAML file, `<%= ENV["NAME"] %>` and `<%= ENV.fetch("NAME", "default") %>` are expanded. Other ERB is an error.

Without `-c`, munagi takes the connection settings from `MUNAGI_CONFIG`, in any form that `-c` takes, and without `-E` the environment from `MUNAGI_ENV`. An empty variable counts as unset.

```sh
export MUNAGI_CONFIG=config/database.yml MUNAGI_ENV=production
munagi apply -f Schemafile --dry-run
```

| option | |
|---|---|
| `-c`, `--config` | connection settings (default: `MUNAGI_CONFIG`) |
| `-E`, `--env` | environment in the config (default: `MUNAGI_ENV`, or development) |
| `-f`, `--file` | Schemafile to apply (default: Schemafile) |
| `-o`, `--output` | file to export to (default: stdout) |
| `--dry-run` | print the SQL without running it |
| `--drop-table` | drop tables that are missing from the Schemafile |
| `--allow-pk-change` | change primary keys; without it a difference is only warned about |
| `--split` | export each table to its own file |
| `-t`, `--tables` | only these tables |
| `--ignore-tables` | skip tables matching these regexps |
| `--plugin` | extend the Schemafile with this program; may be repeated (see [Plugins](#plugins)) |

`apply` runs the schema changes, then the `execute` statements. On PostgreSQL the schema changes run in one transaction. MySQL cannot roll back DDL, so changes made before a failure stay.

The `execute` statements are not compared with the database: they run on every apply, even when the schema has no change. `apply` prints them after the schema changes, or after `-- No change`, under the line `-- execute statements (run on every apply)`.

## Client libraries

munagi loads libpq or libmysqlclient (or MariaDB Connector/C) when it connects, so only the library of the database in use has to be installed. If it is not found in the usual places, set `MUNAGI_LIBPQ` or `MUNAGI_LIBMYSQLCLIENT` to its path.

## Schemafile

```ruby
create_table "users", comment: "users", force: :cascade do |t|
  t.string "name", limit: 255, null: false
  t.decimal "score", precision: 10, scale: 2
  t.datetime "joined_at", default: -> { "CURRENT_TIMESTAMP" }
  t.timestamps
  t.index ["name"], name: "idx_name", unique: true
end

create_table "posts", force: :cascade do |t|
  t.references "user", null: false
  t.string "title"
end

add_foreign_key "posts", "users", on_delete: :cascade

create_view "user_posts", sql_definition: <<-SQL
  SELECT users.name,
      posts.title
     FROM users
       JOIN posts ON posts.user_id = users.id
SQL

execute "CREATE OR REPLACE FUNCTION ..."
require "other.schema"
```

A Rails `db/schema.rb` can be applied as is.

Supported:

- `create_table` with `id`, `primary_key`, `comment` and `force`
- Rails column types and `t.column "name", "<sql type>"`
- column options `limit`, `precision`, `scale`, `null`, `default` (including lambdas), `comment` and `index`
- `t.references`, `t.timestamps`, `t.index` and `add_index` with `name`, `unique`, `where` and `order`
- `add_foreign_key`, `execute` without a condition block, `require`
- `create_view "name", sql_definition: <<-SQL ... SQL`, in the form the scenic gem writes, and `materialized: true` on PostgreSQL. The database stores the query in its own layout; spacing and case are ignored, but otherwise write it as `export` prints it. On PostgreSQL a view that looks changed is created as a temporary view and compared as the database prints it, so the layout of another PostgreSQL version is the same view. A changed view is dropped and created again, together with the views that use it. With `--drop-table`, views no longer in the Schemafile are dropped. Indexes on a materialized view are given with `add_index` after it, as Rails writes them.
- `renamed_from` on `create_table` and on columns, as in Ridgepole. The table or column is renamed when the database has the old name and not the new one. Indexes keep their names, so give them explicit names that do not depend on the table name.
- `t.virtual "name", type: :string, as: "<expression>", stored: true` for generated columns. A changed expression drops the column and adds it again, with the indexes on it. The expression is compared as the database prints it: on PostgreSQL as for views, on MySQL write it as `export` prints it.
- `t.check_constraint` and `add_check_constraint` with `name` and `validate`. The database rewrites the expression when it stores it, so write it as `export` prints it, or the constraint is recreated on every apply. On MySQL `validate: false` is ignored.

PostgreSQL:

- types such as `jsonb`, `uuid`, `inet` and `citext`, the `array` column option, `enable_extension`, and `using` and `opclass` for indexes
- `enable_extension` with a schema, such as `"pg_catalog.plpgsql"` as Rails 8.1 writes it; the extension is created in that schema
- defaults of `json` and `jsonb` columns as Ruby hashes and arrays, such as `default: {}`
- pgvector's `t.vector`, `t.halfvec` and `t.sparsevec`, with the dimensions in `limit`
- `t.unique_constraint` and `add_unique_constraint` with `name`, `deferrable` and `nulls_not_distinct`; `t.exclusion_constraint` and `add_exclusion_constraint` with `name`, `using`, `where` and `deferrable`. A changed constraint is dropped and added again.
- partitioning: `create_table` with `options: "PARTITION BY RANGE (...)"`, and the partitions with `create_partition "name", partition_of: "parent", for_values: "FROM (...) TO (...)"` (or `default: true`, and `options: "PARTITION BY ..."` for a partition that is partitioned itself). New partitions are created; a partition with other bounds is only warned about, and with `--drop-table` partitions no longer in the Schemafile are dropped.
- `create_enum` and `t.enum` with `enum_type`. New values are added with `ALTER TYPE ... ADD VALUE`; removing or reordering values is only warned about, since PostgreSQL cannot do it. A value added in the same apply cannot be used yet, for example as a default, because the apply runs in one transaction. With `--drop-table`, an enum no longer in the Schemafile is dropped.

MySQL (8.0 or later):

- table options `charset`, `collation` and `options: "ENGINE=..."`; they are used when a table is created, and a difference is only warned about
- column options `unsigned`, `size` for text and binary, and `collation`; a column `collation` is compared only when the Schemafile gives it
- index options `length` and `type: :fulltext` or `:spatial`
- indexes on expressions, written as one expression (`t.index "lower(name)", name: ...`) or as the key parts `export` prints, which may mix expressions and columns
- an index MySQL creates for a foreign key need not be declared
- partitioning in `options: "PARTITION BY ..."`, including the partition list. It is used when a table is created, and a difference is only warned about.

Primary keys change only with `--allow-pk-change`. When the key columns stay the same, only the columns are changed; otherwise the key is dropped and added again, which fails while foreign keys refer to it.

Differences from Ridgepole:

- The main modes are subcommands: `apply` and `export` instead of `-a` and `-e`. There is no `-d`: `apply --dry-run` shows the difference.
- `--dry-run` prints SQL, not migration code.
- `char(n)` is exported as `t.column "name", "char(n)"`, not as `t.string`, so that the type is kept.

## Plugins

A plugin handles what an application adds to the Rails schema DSL, such as a column type of its own or a gem's statements. It is a program, run with `ruby` when its name ends in `.rb` (`MUNAGI_RUBY` names another Ruby), and only `--plugin` on the command line names it, so a Schemafile still cannot run code. munagi runs it with the adapter, `postgresql` or `mysql`, in `MUNAGI_ADAPTER`:

- `PLUGIN type NAME` for a column type munagi does not know, in `t.NAME`, `id:` or `type:`: the plugin prints the SQL type. munagi asks once for each type.
- `PLUGIN call top`, or `PLUGIN call table NAME` in the body of table NAME, for a statement munagi does not know: munagi writes the statement's source to the plugin, which prints the Schemafile that replaces it. That Schemafile is not expanded again.

A plugin exits with 1 to leave the request to the next plugin, or to munagi, which reports the statement as unsupported. Any other failure is an error. `export` does not use plugins: it prints what the database has, such as `t.binary` for a type a plugin mapped.

```ruby
# uuid.rb: store uuid columns as binary(16) on MySQL
exit 1 unless ARGV == %w[type uuid] && ENV["MUNAGI_ADAPTER"] == "mysql"

puts "binary(16)"
```

```sh
munagi apply -c database.yml -f Schemafile --plugin uuid.rb
```

`test/oss/plugins` has a plugin that turns `create_trigger` of the hair_trigger gem into `execute` statements. Like any `execute`, they run on every apply.

## Build

munagi needs a Spinel checkout built with `make deps && make`.

```sh
make SPINEL_DIR=/path/to/spinel
```

Tests need a database server for each adapter to test, with `psql` or `mysql` in PATH. The database in each URL is dropped and recreated.

```sh
MUNAGI_TEST_PG_URL=postgres://postgres:pass@127.0.0.1:5432/munagi_test \
MUNAGI_TEST_MYSQL_URL=mysql2://root:pass@127.0.0.1:3306/munagi_test \
make test
```

CI runs the tests against every major version that is not past its end of life: PostgreSQL 15 to 19, and MySQL 8.4, 9.7 and 26.10.

Each test case is a YAML file in `test/cases`: `cli` runs without a database, `postgresql` and `mysql` against the database of each URL. A case gives a Schemafile `to` (and optionally `from`) and the SQL `sql` that turns one into the other, which is checked against the database, or a list of commands in `steps` with their expected output. `test/run.rb` describes the keys. `./test/run.rb PATTERN...` runs only the cases whose path contains a pattern.

`make test-oss` applies the `db/schema.rb` of open source Rails applications, which it downloads on every run, and checks that a second apply and the export find no change. Each application is a YAML file in `test/oss` that names the repository, the commit and the adapter; to add one, add a file. A schema that munagi cannot apply yet has `pending` with the reason: its failure is not counted, and once it passes the test fails until `pending` is removed. `test/oss.rb` describes the keys.

`make coverage` runs the same tests with a binary built with `--coverage` and writes .gcov files for munagi's sources to `build/cov/gcov`, and the same counts in Codecov's JSON format to `build/cov/codecov.json`, which CI uploads. Spinel's `#line` directives map the counts to the Ruby lines; the counts are approximate, since one line of Ruby may become one C expression with several branches.

## Release

Set the version in `lib/munagi/version.rb`, merge it, and push the tag `vX.Y.Z`. The Release workflow builds the binaries, makes the archives and `checksums.txt`, attests them and creates the GitHub release. It also pushes the demo image, which `demo/Dockerfile` builds from the source; a change to `demo/` on main pushes it again. The Linux binaries are built on Debian 12, so that they need only glibc 2.34.
