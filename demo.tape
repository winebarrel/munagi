# Records the demo for the README. Connects with the libpq environment
# variables (PGHOST, PGPORT, PGUSER, PGPASSWORD) and recreates the
# munagi_demo database on it.
#
#   PGHOST=127.0.0.1 PGUSER=postgres PGPASSWORD=pass make demo

Output demo.gif
Output demo.mp4

Set Shell "bash"
Set FontSize 20
Set Width 1500
Set Height 860
Set Padding 20
Set TypingSpeed 40ms

Hide
Type `export PATH="$PWD:$PATH" PS1='$ '` Enter
Type `psql -q -c 'DROP DATABASE IF EXISTS munagi_demo' -c 'CREATE DATABASE munagi_demo' postgres` Enter
Type `cd "$(mktemp -d)" && clear` Enter
Show

# Config
Type "# Connection settings in the style of database.yml" Enter
Sleep 1s
Type "cat <<'EOF' > database.yml" Enter
Type@3ms "development:" Enter
Type@3ms "  adapter: postgresql" Enter
Type@3ms "  database: munagi_demo" Enter
Type@3ms "EOF" Enter
Sleep 1s
Type "# munagi reads them from MUNAGI_CONFIG when -c is not given" Enter
Sleep 1s
Type "export MUNAGI_CONFIG=database.yml" Enter
Sleep 2s

# Schemafile
Enter
Type "# Write the desired schema with the Rails schema DSL" Enter
Sleep 1s
Type "cat <<'EOF' > Schemafile" Enter
Type@3ms `create_table "users", force: :cascade do |t|` Enter
Type@3ms `  t.string "name", null: false` Enter
Type@3ms `  t.timestamps` Enter
Type@3ms `  t.index ["name"], unique: true` Enter
Type@3ms `end` Enter
Type@3ms "EOF" Enter
Sleep 3s

# Dry run
Enter
Type "# Preview the SQL" Enter
Sleep 1s
Type "munagi apply --dry-run" Enter
Sleep 4s

# Apply
Hide
Type "clear" Enter
Sleep 300ms
Show
Type "# Apply the Schemafile to the database" Enter
Sleep 1s
Type "munagi apply" Enter
Sleep 4s

# Modify
Hide
Type "clear" Enter
Sleep 300ms
Show
Type "# Add a column and a table to the Schemafile" Enter
Sleep 1s
Type "cp Schemafile Schemafile.bak" Enter
Type "cat <<'EOF' > Schemafile" Enter
Type@3ms `create_table "users", force: :cascade do |t|` Enter
Type@3ms `  t.string "name", null: false` Enter
Type@3ms `  t.string "email"` Enter
Type@3ms `  t.timestamps` Enter
Type@3ms `  t.index ["name"], unique: true` Enter
Type@3ms `end` Enter
Type@3ms `` Enter
Type@3ms `create_table "posts", force: :cascade do |t|` Enter
Type@3ms `  t.references "user", null: false, foreign_key: true` Enter
Type@3ms `  t.string "title"` Enter
Type@3ms `end` Enter
Type@3ms "EOF" Enter
Type "diff -u --color Schemafile.bak Schemafile" Enter
Sleep 4s

# Diff
Hide
Type "clear" Enter
Sleep 300ms
Show
Type "# Compare the database with the Schemafile" Enter
Sleep 1s
Type "munagi diff database.yml Schemafile" Enter
Sleep 4s

# Apply
Enter
Type "# Apply only the difference" Enter
Sleep 1s
Type "munagi apply" Enter
Sleep 4s

# Verify
Enter
Type "# Nothing is left to apply" Enter
Sleep 1s
Type "munagi apply --dry-run" Enter
Sleep 3s

# Export
Hide
Type "clear" Enter
Sleep 300ms
Show
Type "# Export the database schema" Enter
Sleep 1s
Type "munagi export" Enter
Sleep 6s
