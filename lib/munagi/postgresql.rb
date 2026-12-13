module Munagi
  class PostgreSQL < Dialect
    SAME_NAME = %w[
      boolean date text bigint money json jsonb uuid inet cidr macaddr macaddr8 citext hstore ltree xml
      tsvector tsquery point line lseg box path polygon circle interval daterange int4range int8range
      numrange tsrange tstzrange oid
    ].freeze

    ALIASES = {
      "varchar" => "character varying",
      "char" => "character",
      "int" => "integer",
      "int4" => "integer",
      "int8" => "bigint",
      "int2" => "smallint",
      "bool" => "boolean",
      "float8" => "double precision",
      "float4" => "real",
      "decimal" => "numeric",
      "timestamp" => "timestamp without time zone",
      "timestamptz" => "timestamp with time zone",
      "time" => "time without time zone",
      "timetz" => "time with time zone",
      "varbit" => "bit varying"
    }.freeze

    ACTIONS = { "CASCADE" => "cascade", "SET NULL" => "nullify", "RESTRICT" => "restrict" }.freeze
    # pgvector's types, with the dimensions in limit.
    VECTOR_TYPES = %w[vector halfvec sparsevec].freeze
    TYPES = (COMMON_TYPES + %w[timestamptz bit bit_varying serial bigserial] + SAME_NAME + VECTOR_TYPES).uniq.freeze

    def name
      "postgresql"
    end

    def column_types
      TYPES
    end

    def quote(name)
      "\"" + name.gsub("\"", "\"\"") + "\""
    end

    def transactional?
      true
    end

    def pk_default(type)
      type == "uuid" ? "gen_random_uuid()" : nil
    end

    def serial_integer_id
      "id: :serial"
    end

    # Types are kept in the form format_type() prints, such as
    # "character varying(255)".
    def to_sql(spec)
      limit = spec.limit
      precision = spec.precision
      case spec.type
      when "string"
        limit ? "character varying(#{limit})" : "character varying"
      when "integer"
        return "smallint" if limit && limit <= 2
        return "bigint" if limit && limit > 4

        "integer"
      when "float"
        limit && limit <= 24 ? "real" : "double precision"
      when "decimal", "numeric"
        return "numeric" if precision.nil? || precision.negative?

        "numeric(#{precision},#{spec.scale || 0})"
      when "datetime", "timestamp"
        temporal("timestamp", "without", precision, 6)
      when "timestamptz"
        temporal("timestamp", "with", precision, 6)
      when "time"
        temporal("time", "without", precision, -1)
      when "binary"
        "bytea"
      when "bit"
        "bit(#{limit || 1})"
      when "bit_varying"
        limit ? "bit varying(#{limit})" : "bit varying"
      when "vector", "halfvec", "sparsevec"
        limit ? "#{spec.type}(#{limit})" : spec.type
      else
        return spec.type if SAME_NAME.include?(spec.type)

        raise Error, "unknown column type: #{spec.type}"
      end
    end

    def temporal(base, zone, precision, default)
      p = if precision.nil?
            -1
          else
            (precision.negative? ? default : precision)
          end
      p.negative? ? "#{base} #{zone} time zone" : "#{base}(#{p}) #{zone} time zone"
    end

    def canonical(sql)
      s = Util.squish(sql.downcase)
      m = s.match(/\A([a-z0-9 ]+?)\s*(\(.*\))?\z/)
      return s if m.nil?

      base = m[1]
      args = (m[2] || "").gsub(" ", "")
      base = ALIASES[base] || base
      if (z = base.match(/\A(timestamp|time) (with|without) time zone\z/))
        return "#{z[1]}#{args} #{z[2]} time zone"
      end
      return "numeric(#{args[1..-2]},0)" if base == "numeric" && !args.empty? && !args.include?(",")

      base + args
    end

    def numeric?(sql)
      s = canonical(sql)
      ["smallint", "integer", "bigint", "real", "double precision"].include?(s) || s.start_with?("numeric")
    end

    def from_sql(sql)
      s = canonical(sql)
      return DumpType.new("integer", ["limit: 2"]) if s == "smallint"
      return DumpType.new("integer", []) if s == "integer"
      return DumpType.new("float", ["limit: 24"]) if s == "real"
      return DumpType.new("float", []) if s == "double precision"
      return DumpType.new("binary", []) if s == "bytea"
      return DumpType.new("string", []) if s == "character varying"
      return DumpType.new("decimal", []) if s == "numeric"
      return DumpType.new("bit_varying", []) if s == "bit varying"
      return DumpType.new(s, []) if SAME_NAME.include?(s)

      if (m = s.match(/\Acharacter varying\((\d+)\)\z/))
        return DumpType.new("string", ["limit: #{m[1]}"])
      end

      if (m = s.match(/\Anumeric\((\d+),(\d+)\)\z/))
        opts = ["precision: #{m[1]}"]
        opts << "scale: #{m[2]}" if m[2] != "0"
        return DumpType.new("decimal", opts)
      end
      if (m = s.match(/\Abit\((\d+)\)\z/))
        return DumpType.new("bit", ["limit: #{m[1]}"])
      end
      if (m = s.match(/\Abit varying\((\d+)\)\z/))
        return DumpType.new("bit_varying", ["limit: #{m[1]}"])
      end
      if (m = s.match(/\A(vector|halfvec|sparsevec)(\((\d+)\))?\z/))
        return DumpType.new(m[1], m[3] ? ["limit: #{m[3]}"] : [])
      end

      if (m = s.match(/\A(timestamp|time)(\((\d+)\))? (with|without) time zone\z/))
        if m[1] == "time"
          return DumpType.new("time", m[3] ? ["precision: #{m[3]}"] : []) if m[4] == "without"
        else
          type = m[4] == "with" ? "timestamptz" : "datetime"
          return DumpType.new(type, []) if m[3] == "6"

          return DumpType.new(type, m[3] ? ["precision: #{m[3]}"] : ["precision: nil"])
        end
      end

      DumpType.new("column", [], sql)
    end

    # A default lambda may give a literal, such as -> { "'{}'::jsonb" }:
    # compare it as the database reads it back.
    def same_default?(a, b)
      x = literal_default(a.default, a.array)
      y = literal_default(b.default, b.array)
      return y.nil? if x.nil?
      return false if y.nil?

      x.same?(y, numeric?(a.sql_type) && !a.array)
    end

    def literal_default(v, is_array)
      return v if v.nil? || v.kind != "expr"

      parse_default(v.text, is_array)
    end

    def value_sql(v)
      return literal("{" + v.items.map { |i| array_element(i) }.join(",") + "}") if v.kind == "array"

      super
    end

    def array_element(s)
      return s if s.match?(/\A[^\s{},"\\]+\z/) && s.downcase != "null"

      "\"" + s.gsub("\\", "\\\\\\\\").gsub("\"", "\\\\\"") + "\""
    end

    # DDL

    # "schema.name" creates the extension in that schema, as Rails does.
    def create_extension(name)
      parts = name.split(".")
      sql = "CREATE EXTENSION IF NOT EXISTS #{quote(parts.last)}"
      sql += " SCHEMA #{quote(parts.first)}" if parts.length > 1
      [sql]
    end

    # The type as format_type() prints it: quoted only when it has to be.
    def enum_type_sql(name)
      name.match?(/\A[a-z_][a-z0-9_]*\z/) ? name : quote(name)
    end

    def create_enum(name, values)
      ["CREATE TYPE #{quote(name)} AS ENUM (" + values.map { |v| literal(v) }.join(", ") + ")"]
    end

    def add_enum_value(name, value, position, neighbor)
      s = "ALTER TYPE #{quote(name)} ADD VALUE #{literal(value)}"
      s += " #{position} #{literal(neighbor)}" unless neighbor.nil?
      [s]
    end

    def drop_enum(name)
      ["DROP TYPE #{quote(name)}"]
    end

    def column_type(c)
      if c.serial? && !c.array
        case canonical(c.sql_type)
        when "smallint" then return "smallserial"
        when "integer" then return "serial"
        when "bigint" then return "bigserial"
        end
      end
      c.full_type
    end

    def column_def(c)
      s = "#{quote(c.name)} #{column_type(c)}"
      d = c.default
      s += " GENERATED ALWAYS AS (#{c.generated})#{" STORED" if c.stored}" unless c.generated.nil?
      s += " DEFAULT #{value_sql(d)}" if !d.nil? && !d.serial?
      s += " NOT NULL" unless c.null
      s
    end

    def comment_column(table, column, comment)
      "COMMENT ON COLUMN #{quote(table)}.#{quote(column)} IS #{comment.nil? ? "NULL" : literal(comment)}"
    end

    def create_table(t)
      defs = t.columns.map { |c| "  " + column_def(c) }
      defs << ("  PRIMARY KEY (" + t.primary_key.map { |c| quote(c) }.join(", ") + ")") unless t.primary_key.empty?
      t.constraints.each { |c| defs << ("  " + constraint_def(c)) if c.validate }
      sql = "CREATE TABLE #{quote(t.name)} (\n" + defs.join(",\n") + "\n)"
      sql += " PARTITION BY #{t.partition_by}" unless t.partition_by.nil?
      sqls = [sql]
      t.constraints.each { |c| sqls.concat(add_constraint(t, c)) unless c.validate }
      sqls << "COMMENT ON TABLE #{quote(t.name)} IS #{literal(t.comment)}" unless t.comment.nil?
      t.columns.each do |c|
        sqls << comment_column(t.name, c.name, c.comment) unless c.comment.nil?
      end
      sqls
    end

    def add_column(t, c)
      sqls = ["ALTER TABLE #{quote(t.name)} ADD COLUMN #{column_def(c)}"]
      sqls << comment_column(t.name, c.name, c.comment) unless c.comment.nil?
      sqls
    end

    def alter_column(t, current, desired)
      table = quote(t.name)
      col = quote(desired.name)
      sqls = []
      unless same_type?(current, desired)
        s = "ALTER TABLE #{table} ALTER COLUMN #{col} TYPE #{desired.full_type}"
        # Neither text nor an enum converts to the other implicitly.
        s += " USING #{col}::text::#{desired.full_type}" unless current.enum_type.nil? && desired.enum_type.nil?
        sqls << s
      end

      unless same_default?(current, desired)
        d = desired.default
        if current.serial? || (!d.nil? && d.serial?)
          Munagi.warn("default of `#{t.name}.#{desired.name}` differs, but munagi does not change serial columns")
        elsif d.nil?
          sqls << "ALTER TABLE #{table} ALTER COLUMN #{col} DROP DEFAULT"
        else
          sqls << "ALTER TABLE #{table} ALTER COLUMN #{col} SET DEFAULT #{value_sql(d)}"
        end
      end

      if current.null != desired.null
        sqls << "ALTER TABLE #{table} ALTER COLUMN #{col} #{desired.null ? "DROP" : "SET"} NOT NULL"
      end
      sqls << comment_column(t.name, desired.name, desired.comment) if current.comment != desired.comment
      sqls
    end

    def create_index(i)
      cols = if i.expression.nil?
               i.columns.map do |c|
                 s = quote(c)
                 s += " #{i.opclasses[c]}" if i.opclasses.key?(c)
                 i.orders[c] == "desc" ? "#{s} DESC" : s
               end.join(", ")
             else
               i.expression
             end
      s = "CREATE #{"UNIQUE " if i.unique}INDEX #{quote(i.name)} ON #{quote(i.table)} USING #{i.access_method} (#{cols})"
      s += " WHERE #{i.where}" unless i.where.nil?
      [s]
    end

    def drop_index(i)
      ["DROP INDEX #{quote(i.name)}"]
    end

    def table_comment(t)
      ["COMMENT ON TABLE #{quote(t.name)} IS #{t.comment.nil? ? "NULL" : literal(t.comment)}"]
    end

    def create_partition(p)
      s = "CREATE TABLE #{quote(p.name)} PARTITION OF #{quote(p.parent)} " +
          (p.bound.casecmp?("DEFAULT") ? "DEFAULT" : "FOR VALUES #{p.bound}")
      s += " PARTITION BY #{p.partition_by}" unless p.partition_by.nil?
      [s]
    end

    def supports_materialized_view?
      true
    end

    def create_view(v)
      ["CREATE #{"MATERIALIZED " if v.materialized}VIEW #{quote(v.name)} AS\n#{v.definition}"]
    end

    # pg_get_viewdef(), pg_get_expr(), pg_get_constraintdef() and
    # pg_get_indexdef() print in a layout that differs between versions:
    # before 16 they add parentheses. What looks changed is made again in a
    # transaction that is rolled back, and printed again; when that is what
    # the database has, it is the same. When it cannot be made, as when a
    # view uses a new table, it is left as it is.
    def normalize(db, current, dsl)
      dsl.views.each_key do |n|
        v = dsl.views[n]
        cur = current.views[n]
        next if cur.nil?

        v.indexes.each { |i| normalize_index(db, n, cur.index(i.name), i) }
        next if cur.same?(v)

        d = rolled_back(db, ["CREATE TEMPORARY VIEW munagi_normalized AS\n#{v.definition}"],
                        "SELECT pg_get_viewdef('munagi_normalized'::regclass, true) AS def")
        v.definition = cur.definition if !d.nil? && Util.squish(Util.strip_sql(d)).downcase == Util.squish(cur.definition).downcase
      end
      dsl.tables.each_key do |n|
        cur = current.tables[n]
        next if cur.nil?

        t = dsl.tables[n]
        t.columns.each { |c| normalize_generated(db, cur, c) }
        t.constraints.each { |c| normalize_check(db, cur, c) }
        t.indexes.each { |i| normalize_index(db, n, cur.index(i.name), i) }
      end
    end

    def normalize_check(db, table, c)
      old = table.constraint(c.name)
      return if c.kind != "check" || old.nil? || old.kind != "check" || same_expression?(old.expression, c.expression)

      d = rolled_back(db, ["CREATE TEMPORARY TABLE munagi_normalized (LIKE #{quote(table.name)})",
                           "ALTER TABLE munagi_normalized ADD CONSTRAINT munagi_check CHECK (#{c.expression}) NOT VALID"],
                      "SELECT pg_get_constraintdef(oid, true) AS def FROM pg_constraint " \
                      "WHERE conrelid = 'munagi_normalized'::regclass AND conname = 'munagi_check'")
      return if d.nil?

      m = d.match(/\ACHECK \((.+)\)( NOT VALID)?\z/m)
      c.expression = old.expression if !m.nil? && same_expression?(m[1], old.expression)
    end

    # An index on `relation`, a table or a materialized view, made again on
    # a temporary table with its columns.
    def normalize_index(db, relation, old, i)
      return if old.nil? || same_index?(old, i)

      tmp = Index.new("munagi_index", "munagi_normalized")
      tmp.columns = i.columns
      tmp.expression = i.expression
      tmp.unique = i.unique
      tmp.access_method = i.access_method
      tmp.where = i.where
      tmp.orders = i.orders
      tmp.opclasses = i.opclasses
      d = rolled_back(db, ["CREATE TEMPORARY TABLE munagi_normalized (LIKE #{quote(relation)})"] + create_index(tmp),
                      "SELECT pg_get_indexdef('munagi_index'::regclass) AS def")
      return if d.nil?

      parsed = parse_index(old.name, old.table, d)
      return if parsed.nil? || !same_index?(old, parsed)

      i.columns = old.columns
      i.expression = old.expression
      i.where = old.where
      i.orders = old.orders
      i.opclasses = old.opclasses
    end

    def normalize_generated(db, table, c)
      old = table.column(c.name)
      return if old.nil? || old.generated.nil? || c.generated.nil? || same_generated?(old, c)

      d = rolled_back(db, ["CREATE TEMPORARY TABLE munagi_normalized (LIKE #{quote(table.name)})",
                           "ALTER TABLE munagi_normalized ADD COLUMN munagi_generated #{old.full_type} " \
                           "GENERATED ALWAYS AS (#{c.generated}) STORED"], <<~SQL)
                             SELECT pg_get_expr(d.adbin, d.adrelid) AS def
                             FROM pg_attrdef d
                             JOIN pg_attribute a ON a.attrelid = d.adrelid AND a.attnum = d.adnum
                             WHERE d.adrelid = 'munagi_normalized'::regclass AND a.attname = 'munagi_generated'
                           SQL
      c.generated = old.generated if !d.nil? && Util.squish_parens(d).downcase == Util.squish_parens(old.generated).downcase
    end

    # Run the statements and the query in a transaction that is rolled
    # back. The first column of the query's first row, or nil on an error.
    def rolled_back(db, sqls, query)
      db.exec("BEGIN")
      sqls.each { |s| db.exec(s) }
      rows = db.query(query)
      rows.empty? ? nil : rows[0].str("def")
    rescue Error
      nil
    ensure
      db.exec("ROLLBACK")
    end

    def supports_constraint?(_kind)
      true
    end

    def constraint_def(c)
      s = case c.kind
          when "unique"
            cols = c.columns.map { |col| quote(col) }.join(", ")
            "CONSTRAINT #{quote(c.name)} UNIQUE#{" NULLS NOT DISTINCT" if c.nulls_not_distinct} (#{cols})"
          when "exclusion"
            e = "CONSTRAINT #{quote(c.name)} EXCLUDE"
            e += " USING #{c.access_method}" unless c.access_method.nil?
            e += " (#{c.expression})"
            e += " WHERE (#{c.where})" unless c.where.nil?
            e
          else
            return super
          end
      s += " DEFERRABLE INITIALLY #{c.deferrable.upcase}" unless c.deferrable.nil?
      s
    end

    def add_constraint(t, c)
      s = "ALTER TABLE #{quote(t.name)} ADD #{constraint_def(c)}"
      s += " NOT VALID" unless c.validate
      [s]
    end

    # NOT VALID to valid is VALIDATE CONSTRAINT. The other way round is left
    # alone: an existing constraint that has been checked stays checked.
    def change_constraint(t, current, desired)
      return nil if current.kind != desired.kind
      return same_constraint?(current, desired) ? [] : nil if current.kind != "check"
      return nil unless same_expression?(current.expression, desired.expression)
      return [] if current.validate || !desired.validate

      ["ALTER TABLE #{quote(t.name)} VALIDATE CONSTRAINT #{quote(desired.name)}"]
    end

    def change_primary_key(current, desired, sqls)
      out = []
      unless current.primary_key.empty?
        out << "ALTER TABLE #{quote(desired.name)} DROP CONSTRAINT #{quote(current.primary_key_name || "#{current.name}_pkey")}"
      end
      out.concat(sqls)
      unless desired.primary_key.empty?
        out << "ALTER TABLE #{quote(desired.name)} ADD PRIMARY KEY (#{desired.primary_key.map { |c| quote(c) }.join(", ")})"
      end
      out
    end

    def same_constraint?(a, b)
      return false if a.deferrable != b.deferrable

      if a.kind == "unique"
        a.columns == b.columns && a.nulls_not_distinct == b.nulls_not_distinct
      else
        same_expression?(a.expression, b.expression) && (a.access_method || "gist") == (b.access_method || "gist") &&
          same_expression?(a.where || "", b.where || "")
      end
    end

    def drop_foreign_key(fk)
      ["ALTER TABLE #{quote(fk.from_table)} DROP CONSTRAINT #{quote(fk.name)}"]
    end

    # Schemafile output

    def table_options(t)
      t.partition_by.nil? ? [] : ["options: #{"PARTITION BY #{t.partition_by}".inspect}"]
    end

    def index_options(i)
      opts = []
      unless i.opclasses.empty?
        ops = i.opclasses.values.uniq
        opts << if ops.length == 1 && i.opclasses.length == i.columns.length
                  "opclass: :#{ops[0]}"
                else
                  "opclass: { " + i.opclasses.keys.map { |k| "#{Util.symbol_key(k)}: :#{i.opclasses[k]}" }.join(", ") + " }"
                end
      end
      opts << "using: :#{i.access_method}" unless i.access_method == "btree"
      opts
    end

    def supports_opclass?
      true
    end

    def supports_array_default?
      true
    end

    # Reading the schema

    def introspect(db)
      schema = Schema.new
      db.query("SELECT extname FROM pg_extension ORDER BY extname").each do |r|
        schema.extensions << r.str("extname")
      end
      load_enums(db, schema)
      load_tables(db, schema)
      load_columns(db, schema)
      load_primary_keys(db, schema)
      load_views(db, schema)
      load_indexes(db, schema)
      load_foreign_keys(db, schema)
      load_check_constraints(db, schema)
      load_unique_and_exclusion_constraints(db, schema)
      schema
    end

    private

    def load_enums(db, schema)
      db.query(<<~SQL).each do |r|
        SELECT t.typname, e.enumlabel
        FROM pg_type t
        JOIN pg_enum e ON e.enumtypid = t.oid
        WHERE t.typnamespace = current_schema()::regnamespace
        ORDER BY t.typname, e.enumsortorder
      SQL
        name = r.str("typname")
        schema.enums[name] = [] unless schema.enums.key?(name)
        schema.enums[name] << r.str("enumlabel")
      end
    end

    def load_tables(db, schema)
      db.query(<<~SQL).each do |r|
        SELECT c.relname, obj_description(c.oid, 'pg_class') AS comment, c.relispartition,
               CASE WHEN c.relkind = 'p' THEN pg_get_partkeydef(c.oid) END AS partition_by,
               pg_get_expr(c.relpartbound, c.oid) AS bound,
               (SELECT p.relname FROM pg_inherits i JOIN pg_class p ON p.oid = i.inhparent
                WHERE i.inhrelid = c.oid) AS parent
        FROM pg_class c
        WHERE c.relnamespace = current_schema()::regnamespace AND c.relkind IN ('r', 'p')
        ORDER BY c.relname
      SQL
        if r.str("relispartition") == "t"
          p = Partition.new(r.str("relname"), r.str("parent"), r.str("bound").sub(/\AFOR VALUES /, ""))
          p.partition_by = r["partition_by"]
          schema.partitions[p.name] = p
          next
        end
        t = Table.new(r.str("relname"))
        t.comment = r["comment"]
        t.partition_by = r["partition_by"]
        schema.tables[t.name] = t
      end
    end

    def load_columns(db, schema)
      db.query(<<~SQL).each do |r|
        SELECT c.relname, a.attname,
               format_type(a.atttypid, a.atttypmod) AS type,
               a.attndims > 0 OR t.typcategory = 'A' AS is_array,
               format_type(CASE WHEN t.typcategory = 'A' THEN t.typelem ELSE a.atttypid END, a.atttypmod) AS elem_type,
               (SELECT et.typname FROM pg_type et
                WHERE et.oid = CASE WHEN t.typcategory = 'A' THEN t.typelem ELSE a.atttypid END
                  AND et.typtype = 'e') AS enum_type,
               a.attnotnull, a.attidentity, a.attgenerated,
               pg_get_expr(d.adbin, d.adrelid) AS default,
               col_description(a.attrelid, a.attnum) AS comment
        FROM pg_attribute a
        JOIN pg_class c ON c.oid = a.attrelid
        JOIN pg_type t ON t.oid = a.atttypid
        LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
        WHERE c.relnamespace = current_schema()::regnamespace AND c.relkind IN ('r', 'p')
          AND a.attnum > 0 AND NOT a.attisdropped
        ORDER BY c.relname, a.attnum
      SQL
        t = schema.tables[r.str("relname")]
        next if t.nil?

        is_array = r.str("is_array") == "t"
        col = Column.new(r.str("attname"), is_array ? r.str("elem_type") : r.str("type"))
        col.array = is_array
        col.enum_type = r["enum_type"]
        col.null = r.str("attnotnull") != "t"
        col.comment = r["comment"]
        # attgenerated is s for a stored generated column and v for a virtual
        # one; pg_attrdef has its expression.
        gen = r.str("attgenerated")
        if %w[s v].include?(gen)
          col.generated = r.str("default")
          col.stored = gen == "s"
        elsif r.str("attidentity") == ""
          col.default = parse_default(r["default"], is_array)
        else
          col.default = Value.new("serial", "")
        end
        t.columns << col
      end
    end

    def parse_default(d, is_array)
      return nil if d.nil?
      return Value.new("serial", "") if d.match?(/\Anextval\('.*'::regclass\)\z/)
      return nil if d.start_with?("NULL::")
      return Value.new("bool", d) if %w[true false].include?(d)

      if (m = d.match(/\A\(?(-?\d+)\)?\z/))
        return Value.new("int", m[1])
      end
      if (m = d.match(/\A\(?(-?\d+\.\d+)\)?\z/))
        return Value.new("float", m[1])
      end

      if (m = d.match(/\A'((?:[^']|'')*)'(::[a-z][\w ".\[\]()]*)?\z/m))
        s = m[1].gsub("''", "'")
        if is_array
          items = parse_array(s)
          return Value.new("array", "", items) unless items.nil?
        end
        return Value.new("str", s)
      end

      Value.new("expr", d)
    end

    # Parse a one-dimensional array literal such as {a,"b c"}.
    def parse_array(s)
      return nil unless s.start_with?("{") && s.end_with?("}")

      body = s[1..-2]
      return [] if body.empty?

      items = []
      cur = +""
      quoted = false
      i = 0
      while i < body.length
        c = body[i]
        if quoted
          if c == "\\"
            i += 1
            cur << body[i]
          elsif c == "\""
            quoted = false
          else
            cur << c
          end
        elsif c == "\""
          quoted = true
        elsif c == ","
          items << cur
          cur = +""
        elsif c == "{"
          return nil
        else
          cur << c
        end
        i += 1
      end
      items << cur
      items
    end

    def load_primary_keys(db, schema)
      db.query(<<~SQL).each do |r|
        SELECT c.relname, a.attname, ic.relname AS pkname
        FROM pg_index i
        JOIN pg_class c ON c.oid = i.indrelid
        JOIN pg_class ic ON ic.oid = i.indexrelid
        JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = ANY(i.indkey)
        WHERE i.indisprimary AND c.relnamespace = current_schema()::regnamespace
        ORDER BY c.relname, array_position(i.indkey::int2[], a.attnum)
      SQL
        t = schema.tables[r.str("relname")]
        next if t.nil?

        t.primary_key << r.str("attname")
        t.primary_key_name = r.str("pkname")
      end
    end

    def load_indexes(db, schema)
      db.query(<<~SQL).each do |r|
        SELECT c.relname, ic.relname AS name, pg_get_indexdef(i.indexrelid) AS def
        FROM pg_index i
        JOIN pg_class c ON c.oid = i.indrelid
        JOIN pg_class ic ON ic.oid = i.indexrelid
        WHERE NOT i.indisprimary AND c.relnamespace = current_schema()::regnamespace
          AND NOT EXISTS (
            SELECT 1 FROM pg_constraint con WHERE con.conindid = i.indexrelid AND con.contype IN ('u', 'x')
          )
        ORDER BY c.relname, ic.relname
      SQL
        rel = r.str("relname")
        t = schema.tables[rel]
        v = schema.views[rel]
        next if t.nil? && v.nil?

        idx = parse_index(r.str("name"), rel, r.str("def"))
        if idx.nil?
          Munagi.warn("cannot parse index `#{r.str("name")}` of `#{rel}`: #{r.str("def")}")
        elsif t.nil?
          v.indexes << idx
        else
          t.indexes << idx
        end
      end
    end

    def parse_index(name, table, defn)
      m = defn.match(/\ACREATE (UNIQUE )?INDEX \S+ ON (?:ONLY )?\S+ USING (\w+) \(/)
      return nil if m.nil?

      rest = defn[m[0].length..]
      depth = 1
      i = 0
      while i < rest.length && depth.positive?
        depth += 1 if rest[i] == "("
        depth -= 1 if rest[i] == ")"
        i += 1
      end
      list = rest[0, i - 1]
      tail = rest[i..].strip

      idx = Index.new(name, table)
      idx.unique = !m[1].nil?
      idx.access_method = m[2]
      unless tail.empty?
        w = tail.match(/\AWHERE (.*)\z/m)
        return nil if w.nil?

        idx.where = Util.squish_parens(w[1])
      end

      simple = true
      cols = []
      Util.split_top(list).each do |elem|
        # pg_get_indexdef() gives an operator class that is not the default.
        em = elem.match(/\A("(?:[^"]|"")+"|\w+)( [\w.]+)?( DESC)?\z/)
        if em.nil?
          simple = false
          break
        end
        c = Util.unquote_ident(em[1])
        cols << c
        op = em[2].nil? ? "" : em[2].strip
        desc = !em[3].nil? || op == "DESC"
        idx.opclasses[c] = op unless op.empty? || op == "DESC"
        idx.orders[c] = "desc" if desc
      end
      if simple
        idx.columns = cols
      else
        idx.orders = {}
        idx.opclasses = {}
        idx.expression = list
      end
      idx
    end

    def load_check_constraints(db, schema)
      db.query(<<~SQL).each do |r|
        SELECT c.relname, con.conname, pg_get_constraintdef(con.oid, true) AS def, con.convalidated
        FROM pg_constraint con
        JOIN pg_class c ON c.oid = con.conrelid
        WHERE con.contype = 'c' AND con.conislocal AND c.relnamespace = current_schema()::regnamespace
        ORDER BY c.relname, con.conname
      SQL
        t = schema.tables[r.str("relname")]
        next if t.nil?

        m = r.str("def").match(/\ACHECK \((.+)\)( NOT VALID)?\z/m)
        if m.nil?
          Munagi.warn("cannot parse check constraint `#{r.str("conname")}` of `#{t.name}`: #{r.str("def")}")
          next
        end
        c = Constraint.new("check", r.str("conname"), t.name)
        c.expression = m[1]
        c.validate = r.str("convalidated") == "t"
        t.constraints << c
      end
    end

    def load_unique_and_exclusion_constraints(db, schema)
      db.query(<<~SQL).each do |r|
        SELECT c.relname, con.conname, con.contype, pg_get_constraintdef(con.oid) AS def,
               con.condeferrable, con.condeferred,
               (SELECT string_agg(quote_ident(a.attname), ',' ORDER BY k.i)
                FROM unnest(con.conkey) WITH ORDINALITY AS k(attnum, i)
                JOIN pg_attribute a ON a.attrelid = con.conrelid AND a.attnum = k.attnum) AS cols
        FROM pg_constraint con
        JOIN pg_class c ON c.oid = con.conrelid
        WHERE con.contype IN ('u', 'x') AND con.conislocal AND c.relnamespace = current_schema()::regnamespace
        ORDER BY c.relname, con.conname
      SQL
        t = schema.tables[r.str("relname")]
        next if t.nil?

        defn = r.str("def").sub(/ DEFERRABLE( INITIALLY (IMMEDIATE|DEFERRED))?\z/, "")
        c = Constraint.new(r.str("contype") == "u" ? "unique" : "exclusion", r.str("conname"), t.name)
        if r.str("condeferrable") == "t"
          c.deferrable = r.str("condeferred") == "t" ? "deferred" : "immediate"
        end
        if c.kind == "unique"
          c.columns = Util.split_top(r.str("cols")).map { |col| Util.unquote_ident(col) }
          c.nulls_not_distinct = defn.start_with?("UNIQUE NULLS NOT DISTINCT")
        else
          # EXCLUDE USING gist (elements) WHERE (predicate). PostgreSQL adds
          # another pair of parentheses around some predicates.
          head = defn
          w = defn.index(" WHERE (")
          unless w.nil?
            head = defn[0, w]
            c.where = Util.squish_parens(defn[(w + 7)..])
          end
          m = head.match(/\AEXCLUDE USING (\S+) \((.+)\)\z/m)
          if m.nil?
            Munagi.warn("cannot parse exclusion constraint `#{c.name}` of `#{t.name}`: #{defn}")
            next
          end
          c.access_method = m[1]
          c.expression = m[2]
        end
        t.constraints << c
      end
    end

    # Views that an extension created are the extension's.
    def load_views(db, schema)
      db.query(<<~SQL).each do |r|
        SELECT c.relname, c.relkind, pg_get_viewdef(c.oid, true) AS def
        FROM pg_class c
        WHERE c.relkind IN ('v', 'm') AND c.relnamespace = current_schema()::regnamespace
          AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.objid = c.oid AND d.deptype = 'e')
        ORDER BY c.relname
      SQL
        name = r.str("relname")
        schema.views[name] = View.new(name, Util.strip_sql(r.str("def")), r.str("relkind") == "m")
      end
    end

    def load_foreign_keys(db, schema)
      db.query(<<~SQL).each do |r|
        SELECT con.conname, c.relname, pg_get_constraintdef(con.oid) AS def
        FROM pg_constraint con
        JOIN pg_class c ON c.oid = con.conrelid
        WHERE con.contype = 'f' AND c.relnamespace = current_schema()::regnamespace
        ORDER BY c.relname, con.conname
      SQL
        next unless schema.tables.key?(r.str("relname"))

        defn = r.str("def")
        m = defn.match(/\AFOREIGN KEY \((.+?)\) REFERENCES (.+?)\((.+?)\)(.*)\z/)
        if m.nil?
          Munagi.warn("cannot parse foreign key `#{r.str("conname")}`: #{defn}")
          next
        end
        to = Util.unquote_ident(m[2].sub(/\A(public|"public")\./, ""))
        fk = ForeignKey.new(r.str("conname"), r.str("relname"), to)
        fk.columns = Util.split_top(m[1]).map { |c| Util.unquote_ident(c) }
        fk.primary_key = Util.split_top(m[3]).map { |c| Util.unquote_ident(c) }
        opts = m[4]
        if (a = opts.match(/ON DELETE (CASCADE|SET NULL|RESTRICT)/))
          fk.on_delete = ACTIONS[a[1]]
        end
        if (a = opts.match(/ON UPDATE (CASCADE|SET NULL|RESTRICT)/))
          fk.on_update = ACTIONS[a[1]]
        end
        schema.foreign_keys << fk
      end
    end
  end
end
