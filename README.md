# munagi

munagi is a schema management tool for PostgreSQL in the style of [Ridgepole](https://github.com/ridgepole/ridgepole). It is compiled to a native binary with [Spinel](https://github.com/matz/spinel), so it needs neither Ruby nor Rails at run time.

The Schemafile uses the Rails schema DSL. munagi reads it with prism and evaluates only declarations, so it cannot run arbitrary Ruby: no variables, loops or method definitions.

## Usage

```sh
munagi export -c database.yml -o Schemafile
munagi apply -c database.yml -f Schemafile --dry-run
munagi apply -c database.yml -f Schemafile
munagi diff Schemafile database.yml
```

`-c` takes a database.yml style file, an inline YAML string, a `postgres://` URL or a libpq keyword string. In a YAML file, `<%= ENV["NAME"] %>` and `<%= ENV.fetch("NAME", "default") %>` are expanded. Other ERB is an error.

| option | |
|---|---|
| `-c`, `--config` | connection settings |
| `-E`, `--env` | environment in the config (default: development) |
| `-f`, `--file` | Schemafile to apply (default: Schemafile) |
| `-o`, `--output` | file to export to (default: stdout) |
| `--dry-run` | print the SQL without running it |
| `--drop-table` | drop tables that are missing from the Schemafile |
| `--split` | export each table to its own file |
| `-t`, `--tables` | only these tables |
| `--ignore-tables` | skip tables matching these regexps |

`apply` runs all schema changes in one transaction, then runs `execute` statements. `diff` exits with 1 when the sources differ.

## Schemafile

```ruby
enable_extension "pgcrypto"

create_table "users", comment: "users", force: :cascade do |t|
  t.string "name", limit: 255, null: false
  t.decimal "score", precision: 10, scale: 2
  t.text "tags", default: [], array: true
  t.datetime "joined_at", default: -> { "CURRENT_TIMESTAMP" }
  t.timestamps
  t.index ["name"], name: "idx_name", unique: true
end

create_table "posts", force: :cascade do |t|
  t.references "user", null: false, foreign_key: true
  t.string "title"
end

add_foreign_key "posts", "users", on_delete: :cascade
execute "CREATE OR REPLACE VIEW ..."
require "other.schema"
```

A Rails `db/schema.rb` can be applied as is.

Supported:

- `create_table` with `id`, `primary_key`, `comment` and `force`
- Rails column types, PostgreSQL types such as `jsonb`, `uuid`, `inet` and `citext`, and `t.column "name", "<sql type>"`
- column options `limit`, `precision`, `scale`, `null`, `default` (including lambdas), `array`, `comment` and `index`
- `t.references`, `t.timestamps`, `t.index` and `add_index` with `name`, `unique`, `using`, `where` and `order`
- `add_foreign_key`, `enable_extension`, `execute` without a condition block, `require`

Not supported yet: views, enums, check constraints, partitions, table renames (`renamed_from`) and primary key changes.

Differences from Ridgepole:

- The main modes are subcommands: `apply`, `export` and `diff` instead of `-a`, `-e` and `-d`.
- `--dry-run` prints SQL, not migration code.
- `character(n)` is exported as `t.column "name", "character(n)"`, not as `t.string`, so that the type is kept.

## Build

munagi needs a Spinel checkout built with `make deps && make`, and libpq.

```sh
make SPINEL_DIR=/path/to/spinel
```

Tests need a PostgreSQL server and `psql`. The database in the URL is dropped and recreated.

```sh
MUNAGI_TEST_URL=postgres://postgres:pass@127.0.0.1:5432/munagi_test make test
```
