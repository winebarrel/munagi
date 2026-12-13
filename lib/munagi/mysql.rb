module Munagi
  class MySQL < Dialect
    TYPES = (COMMON_TYPES + %w[blob unsigned_integer unsigned_bigint serial bigserial]).freeze
    INT_TYPES = %w[tinyint smallint mediumint int bigint].freeze
    TEXT_SIZES = { "tiny" => "tinytext", "medium" => "mediumtext", "long" => "longtext" }.freeze
    BLOB_SIZES = { "tiny" => "tinyblob", "medium" => "mediumblob", "long" => "longblob" }.freeze
    ACTIONS = { "CASCADE" => "cascade", "SET NULL" => "nullify", "RESTRICT" => "restrict" }.freeze

    def name
      "mysql"
    end

    def column_types
      TYPES
    end

    def quote(name)
      "`" + name.gsub("`", "``") + "`"
    end

    def literal(s)
      "'" + s.gsub("\\", "\\\\\\\\").gsub("'", "''") + "'"
    end

    # Types are kept in the form information_schema.COLUMNS.COLUMN_TYPE
    # shows, such as "varchar(255)" or "int unsigned".
    def to_sql(spec)
      limit = spec.limit
      precision = spec.precision
      size = spec.size
      unsigned = spec.unsigned
      type = spec.type
      if %w[unsigned_integer unsigned_bigint].include?(type)
        unsigned = true
        type = type == "unsigned_integer" ? "integer" : "bigint"
      end

      sql = case type
            when "string"
              "varchar(#{limit || 255})"
            when "text"
              sized(limit, size, TEXT_SIZES, "text")
            when "binary", "blob"
              # As Rails: a larger binary is a blob of the size that holds it.
              if type == "binary" && limit && limit <= 0xfff && size.nil?
                "varbinary(#{limit})"
              else
                sized(limit, size, BLOB_SIZES, "blob")
              end
            when "integer"
              if limit.nil? || limit == 4
                "int"
              elsif limit == 1
                "tinyint"
              elsif limit == 2
                "smallint"
              elsif limit == 3
                "mediumint"
              else
                "bigint"
              end
            when "bigint" then "bigint"
            when "float"
              limit && limit > 24 ? "double" : "float"
            when "decimal", "numeric"
              precision.nil? || precision.negative? ? "decimal(10,0)" : "decimal(#{precision},#{spec.scale || 0})"
            when "boolean" then "tinyint(1)"
            when "date" then "date"
            when "json" then "json"
            when "datetime" then temporal("datetime", precision, 6)
            when "timestamp" then temporal("timestamp", precision, 6)
            when "time" then temporal("time", precision, -1)
            else
              raise Error, "unknown column type: #{spec.type}"
            end
      unsigned && numeric?(sql) ? "#{sql} unsigned" : sql
    end

    def sized(limit, size, names, default)
      return names[size] || raise(Error, "unknown size: #{size}") unless size.nil?
      return default if limit.nil?
      return names["tiny"] if limit <= 255
      return default if limit <= 65_535
      return names["medium"] if limit <= 16_777_215

      names["long"]
    end

    def temporal(base, precision, default)
      p = if precision.nil?
            -1
          else
            (precision.negative? ? default : precision)
          end
      p <= 0 ? base : "#{base}(#{p})"
    end

    ALIASES = {
      "integer" => "int", "bool" => "tinyint(1)", "boolean" => "tinyint(1)", "numeric" => "decimal",
      "double precision" => "double", "real" => "double", "character varying" => "varchar", "dec" => "decimal"
    }.freeze

    def canonical(sql)
      # The values of enum and set keep their case and the spaces in them.
      m = Util.squish(sql).match(/\A(enum|set)\s*\((.*)\)\z/i)
      return "#{m[1].downcase}(#{Util.split_top(m[2]).join(",")})" unless m.nil?

      s = Util.squish(sql.downcase)
      m = s.match(/\A([a-z ]+?)\s*(\([^)]*\))?((?: unsigned| zerofill| signed)*)\z/)
      return s if m.nil?

      base = ALIASES[m[1]] || m[1]
      args = (m[2] || "").gsub(" ", "")
      mods = m[3].include?("unsigned") ? " unsigned" : ""
      return base if base == "tinyint(1)"
      return "tinyint(1)#{mods}" if base == "tinyint" && args == "(1)"
      return base + mods if INT_TYPES.include?(base)

      if base == "decimal"
        return "decimal(10,0)#{mods}" if args.empty?
        return "decimal(#{args[1..-2]},0)#{mods}" unless args.include?(",")
      end
      return "#{base}(0)" == "#{base}#{args}" ? base : base + args + mods if %w[datetime timestamp time].include?(base)

      base + args + mods
    end

    def numeric?(sql)
      base = canonical(sql).sub(/\(.*\z/, "").sub(/ unsigned\z/, "")
      INT_TYPES.include?(base) || %w[decimal float double].include?(base)
    end

    def from_sql(sql)
      s = canonical(sql)
      m = s.match(/\A(\w+)(?:\(([^)]*)\))?( unsigned)?\z/)
      return DumpType.new("column", [], sql) if m.nil?

      base = m[1]
      arg = m[2]
      suffix = m[3].nil? ? [] : ["unsigned: true"]
      case base
      when "tinyint"
        return DumpType.new("boolean", []) if arg == "1" && suffix.empty?

        DumpType.new("integer", ["limit: 1"], nil, suffix)
      when "smallint" then DumpType.new("integer", ["limit: 2"], nil, suffix)
      when "mediumint" then DumpType.new("integer", ["limit: 3"], nil, suffix)
      when "int" then DumpType.new("integer", [], nil, suffix)
      when "bigint" then DumpType.new("bigint", [], nil, suffix)
      when "float" then DumpType.new("float", [], nil, suffix)
      when "double" then DumpType.new("float", ["limit: 53"], nil, suffix)
      when "decimal"
        p, sc = (arg || "10,0").split(",")
        opts = ["precision: #{p}"]
        opts << "scale: #{sc}" if sc != "0"
        DumpType.new("decimal", opts, nil, suffix)
      when "varchar"
        DumpType.new("string", arg == "255" ? [] : ["limit: #{arg}"])
      when "text" then DumpType.new("text", [])
      when "tinytext" then DumpType.new("text", ["size: :tiny"])
      when "mediumtext" then DumpType.new("text", ["size: :medium"])
      when "longtext" then DumpType.new("text", ["size: :long"])
      when "varbinary" then DumpType.new("binary", ["limit: #{arg}"])
      when "blob" then DumpType.new("binary", [])
      when "tinyblob" then DumpType.new("binary", ["size: :tiny"])
      when "mediumblob" then DumpType.new("binary", ["size: :medium"])
      when "longblob" then DumpType.new("binary", ["size: :long"])
      when "datetime", "timestamp"
        return DumpType.new(base, []) if arg == "6"

        DumpType.new(base, arg.nil? ? ["precision: nil"] : ["precision: #{arg}"])
      when "time"
        DumpType.new("time", arg.nil? ? [] : ["precision: #{arg}"])
      when "date", "json"
        DumpType.new(base, [])
      else
        DumpType.new("column", [], sql)
      end
    end

    def value_sql(v)
      case v.kind
      when "str" then literal(v.text)
      when "bool" then v.text.upcase
      when "expr"
        v.text.match?(/\A(current_timestamp|now|localtime|localtimestamp)(\(\d*\))?\z/i) ? v.text : "(#{v.text})"
      when "array" then raise Error, "array defaults are not supported on MySQL"
      else v.text
      end
    end

    def same_extra?(current, desired)
      desired.collation.nil? || current.collation == desired.collation
    end

    # DDL

    def column_def(c, collation)
      s = "#{quote(c.name)} #{c.sql_type}"
      s += " COLLATE #{collation}" unless collation.nil?
      s += " GENERATED ALWAYS AS (#{c.generated}) #{c.stored ? "STORED" : "VIRTUAL"}" unless c.generated.nil?
      s += c.null ? " NULL" : " NOT NULL"
      d = c.default
      s += " DEFAULT #{value_sql(d)}" if !d.nil? && !d.serial?
      s += " AUTO_INCREMENT" if c.serial?
      s += " COMMENT #{literal(c.comment)}" unless c.comment.nil?
      s
    end

    def create_table(t)
      defs = t.columns.map { |c| "  " + column_def(c, c.collation) }
      defs << ("  PRIMARY KEY (" + t.primary_key.map { |c| quote(c) }.join(", ") + ")") unless t.primary_key.empty?
      t.constraints.each { |c| defs << ("  " + constraint_def(c)) }
      opts = []
      opts << "ENGINE=#{t.engine}" unless t.engine.nil?
      opts << "DEFAULT CHARSET=#{t.charset}" unless t.charset.nil?
      opts << "COLLATE=#{t.collation}" unless t.collation.nil?
      opts << "COMMENT=#{literal(t.comment)}" unless t.comment.nil?
      sql = "CREATE TABLE #{quote(t.name)} (\n" + defs.join(",\n") + "\n)"
      sql += " " + opts.join(" ") unless opts.empty?
      sql += "\nPARTITION BY #{t.partition_by}" unless t.partition_by.nil?
      [sql]
    end

    # One ALTER TABLE, since MySQL checks only the result: an AUTO_INCREMENT
    # column must be a key at the end, not after each step.
    def change_primary_key(current, desired, sqls)
      prefix = "ALTER TABLE #{quote(desired.name)} "
      clauses = []
      clauses << "DROP PRIMARY KEY" unless current.primary_key.empty?
      sqls.each { |s| clauses << (s.start_with?(prefix) ? s[prefix.length..] : s) }
      clauses << "ADD PRIMARY KEY (#{desired.primary_key.map { |c| quote(c) }.join(", ")})" unless desired.primary_key.empty?
      [prefix + clauses.join(", ")]
    end

    def add_column(t, c)
      ["ALTER TABLE #{quote(t.name)} ADD COLUMN #{column_def(c, c.collation)}"]
    end

    # A difference in AUTO_INCREMENT of a key column is a primary key
    # change, which Diff handles before this.
    def alter_column(t, current, desired)
      ["ALTER TABLE #{quote(t.name)} MODIFY COLUMN #{column_def(desired, desired.collation || current.collation)}"]
    end

    def create_index(i)
      cols = if i.expression.nil?
               i.columns.map do |c|
                 s = quote(c)
                 s += "(#{i.lengths[c]})" if i.lengths.key?(c)
                 s += " DESC" if i.orders[c] == "desc"
                 s
               end.join(", ")
             else
               key_parts(i.expression)
             end
      kind = if i.unique
               "UNIQUE "
             elsif !i.index_type.nil?
               "#{i.index_type.upcase} "
             else
               ""
             end
      ["CREATE #{kind}INDEX #{quote(i.name)} ON #{quote(i.table)} (#{cols})"]
    end

    # An expression index is written either as one expression, lower(name),
    # or as key parts as export prints them: (lower(`name`)), `id` DESC.
    # A part that is neither a column nor in parentheses is an expression.
    def key_parts(expression)
      Util.split_top(expression).map do |part|
        if part.match?(/\A`?\w+`?(\(\d+\))?( (ASC|DESC))?\z/i) ||
           (part.match?(/\A\(.*\)( (ASC|DESC))?\z/im) && Util.balanced?(part.sub(/ (ASC|DESC)\z/i, "")[1..-2]))
          part
        else
          "(#{part})"
        end
      end.join(", ")
    end

    def drop_index(i)
      ["DROP INDEX #{quote(i.name)} ON #{quote(i.table)}"]
    end

    def table_comment(t)
      ["ALTER TABLE #{quote(t.name)} COMMENT = #{literal(t.comment || "")}"]
    end

    def table_options_differ(current, desired)
      %w[charset collation engine].each do |k|
        d = option_of(desired, k)
        next if d.nil?
        return k if d.downcase != (option_of(current, k) || "").downcase
      end
      nil
    end

    # MySQL quotes names and adds ENGINE to each partition.
    def same_partitioning?(a, b)
      super(partitioning_key(a), partitioning_key(b))
    end

    def partitioning_key(s)
      return nil if s.nil?

      s.delete("`").gsub(/\s*ENGINE\s*=\s*\w+/i, "").gsub(/\s+/, "")
    end

    def option_of(t, key)
      case key
      when "charset" then t.charset
      when "collation" then t.collation
      else t.engine
      end
    end

    def drop_foreign_key(fk)
      ["ALTER TABLE #{quote(fk.from_table)} DROP FOREIGN KEY #{quote(fk.name)}"]
    end

    # MySQL creates an index named after a foreign key when the referencing
    # columns have none.
    def implicit_index?(index, schema)
      schema.foreign_keys.any? { |fk| fk.from_table == index.table && fk.name == index.name }
    end

    # Schemafile output

    def table_options(t)
      opts = []
      opts << "charset: #{t.charset.inspect}" unless t.charset.nil?
      opts << "collation: #{t.collation.inspect}" unless t.collation.nil?
      options = []
      options << "ENGINE=#{t.engine}" if !t.engine.nil? && t.engine != "InnoDB"
      options << "PARTITION BY #{t.partition_by}" unless t.partition_by.nil?
      opts << "options: #{options.join(" ").inspect}" unless options.empty?
      opts
    end

    def column_options(c, t)
      c.collation.nil? || c.collation == t.collation ? [] : ["collation: #{c.collation.inspect}"]
    end

    def index_options(i)
      opts = []
      unless i.lengths.empty?
        opts << if i.columns.length == 1 && i.lengths.key?(i.columns[0])
                  "length: #{i.lengths[i.columns[0]]}"
                else
                  "length: { " + i.lengths.keys.map { |k| "#{Util.symbol_key(k)}: #{i.lengths[k]}" }.join(", ") + " }"
                end
      end
      opts << "type: :#{i.index_type}" unless i.index_type.nil?
      opts
    end

    # Reading the schema

    def introspect(db)
      schema = Schema.new
      load_tables(db, schema)
      load_columns(db, schema)
      load_indexes(db, schema)
      load_foreign_keys(db, schema)
      load_check_constraints(db, schema)
      load_views(db, schema)
      schema
    end

    # MySQL quotes the columns of a stored expression; a hand-written one
    # usually does not.
    def same_expression?(a, b)
      super(a.delete("`"), b.delete("`"))
    end

    # MySQL keeps an expression index as key parts with quoted columns:
    # lower(name) comes back as (lower(`name`)).
    def same_index?(current, desired)
      return current.same?(desired) if current.expression.nil? || desired.expression.nil?

      current.same_besides_expression?(desired) &&
        Util.squish(key_parts(current.expression).delete("`")).downcase == Util.squish(key_parts(desired.expression).delete("`")).downcase
    end

    # MySQL has no NOT VALID: validate: false is accepted and ignored.
    def change_constraint(_t, current, desired)
      same_expression?(current.expression, desired.expression) ? [] : nil
    end

    def drop_constraint(t, c)
      ["ALTER TABLE #{quote(t.name)} DROP CHECK #{quote(c.name)}"]
    end

    private

    def load_tables(db, schema)
      db.query(<<~SQL).each do |r|
        SELECT t.TABLE_NAME AS name, t.TABLE_COMMENT AS comment, t.ENGINE AS engine, t.CREATE_OPTIONS AS create_options,
               t.TABLE_COLLATION AS collation, c.CHARACTER_SET_NAME AS charset
        FROM information_schema.TABLES t
        LEFT JOIN information_schema.COLLATIONS c ON c.COLLATION_NAME = t.TABLE_COLLATION
        WHERE t.TABLE_SCHEMA = DATABASE() AND t.TABLE_TYPE = 'BASE TABLE'
        ORDER BY t.TABLE_NAME
      SQL
        t = Table.new(r.str("name"))
        t.comment = r.str("comment") == "" ? nil : r["comment"]
        t.engine = r["engine"]
        t.collation = r["collation"]
        t.charset = r["charset"]
        t.partition_by = partition_clause(db, t.name) if (r["create_options"] || "").include?("partitioned")
        schema.tables[t.name] = t
      end
    end

    # The PARTITION BY clause, which only SHOW CREATE TABLE has whole.
    def partition_clause(db, table)
      sql = ""
      db.query("SHOW CREATE TABLE #{quote(table)}").each { |r| sql = r.str("Create Table") }
      m = sql.match(%r{/\*!\d+ PARTITION BY (.+?)\s*\*/\s*\z}m)
      # Every partition has the table's engine; leave it out.
      m.nil? ? nil : Util.squish(m[1].gsub(/\s*ENGINE = \w+/, ""))
    end

    def load_columns(db, schema)
      db.query(<<~SQL).each do |r|
        SELECT TABLE_NAME AS tbl, COLUMN_NAME AS name, COLUMN_TYPE AS type, IS_NULLABLE AS nullable,
               COLUMN_DEFAULT AS dflt, EXTRA AS extra, COLUMN_COMMENT AS comment, COLLATION_NAME AS collation,
               COLUMN_KEY AS ckey, GENERATION_EXPRESSION AS gen
        FROM information_schema.COLUMNS
        WHERE TABLE_SCHEMA = DATABASE()
        ORDER BY TABLE_NAME, ORDINAL_POSITION
      SQL
        t = schema.tables[r.str("tbl")]
        next if t.nil?

        col = Column.new(r.str("name"), canonical(r.str("type")))
        col.null = r.str("nullable") == "YES"
        col.comment = r.str("comment") == "" ? nil : r["comment"]
        col.collation = r["collation"]
        extra = r.str("extra").upcase
        if extra.include?("VIRTUAL GENERATED") || extra.include?("STORED GENERATED")
          # MySQL writes the quotes of string literals in the expression as \'.
          col.generated = r.str("gen").gsub("\\'", "'")
          col.stored = extra.include?("STORED")
        else
          col.default = parse_default(col.sql_type, r["dflt"], r.str("extra"))
        end
        t.columns << col
      end
    end

    def parse_default(type, d, extra)
      return Value.new("serial", "") if extra.downcase.include?("auto_increment")
      return nil if d.nil?
      return Value.new("expr", d) if extra.upcase.include?("DEFAULT_GENERATED")
      return Value.new("bool", d == "0" ? "false" : "true") if type == "tinyint(1)"

      if numeric?(type)
        return Value.new("int", d) if d.match?(/\A-?\d+\z/)

        return Value.new("float", d)
      end
      Value.new("str", d)
    end

    def load_indexes(db, schema)
      db.query(<<~SQL).each do |r|
        SELECT TABLE_NAME AS tbl, INDEX_NAME AS name, NON_UNIQUE AS non_unique, COLUMN_NAME AS col,
               SUB_PART AS sub_part, INDEX_TYPE AS index_type, COLLATION AS ord, EXPRESSION AS expr
        FROM information_schema.STATISTICS
        WHERE TABLE_SCHEMA = DATABASE()
        ORDER BY TABLE_NAME, INDEX_NAME, SEQ_IN_INDEX
      SQL
        t = schema.tables[r.str("tbl")]
        next if t.nil?

        name = r.str("name")
        col = r["col"]
        if name == "PRIMARY"
          t.primary_key << r.str("col")
          next
        end

        idx = t.index(name)
        if idx.nil?
          idx = Index.new(name, t.name)
          idx.unique = r.str("non_unique") == "0"
          type = r.str("index_type").downcase
          idx.index_type = type unless %w[btree hash].include?(type)
          t.indexes << idx
        end

        desc = r.str("ord") == "D"
        # An index with a functional key part is kept as the list of all
        # its key parts, since columns and expressions may be mixed.
        if col.nil? || !idx.expression.nil?
          to_key_parts(idx)
          if col.nil?
            part = r.str("expr")
            part += " DESC" if desc
          else
            part = key_part(col, r["sub_part"].nil? ? nil : r.str("sub_part").to_i, desc)
          end
          idx.expression = idx.expression.nil? ? part : "#{idx.expression}, #{part}"
          next
        end
        idx.columns << col
        # A spatial index reports a prefix length of its own; it cannot be given.
        idx.lengths[col] = r.str("sub_part").to_i unless r["sub_part"].nil? || idx.index_type == "spatial"
        idx.orders[col] = "desc" if desc
      end
    end

    # Move the columns read so far into the key part list.
    def to_key_parts(idx)
      return if idx.columns.empty?

      idx.expression = idx.columns.map { |c| key_part(c, idx.lengths[c], idx.orders[c] == "desc") }.join(", ")
      idx.columns = []
      idx.lengths = {}
      idx.orders = {}
    end

    def key_part(col, length, desc)
      s = quote(col)
      s += "(#{length})" unless length.nil?
      s += " DESC" if desc
      s
    end

    # MySQL qualifies every name with the database; drop it so that the
    # Schemafile does not depend on the database name.
    def load_views(db, schema)
      db.query(<<~SQL).each do |r|
        SELECT TABLE_NAME AS name, VIEW_DEFINITION AS def, DATABASE() AS db
        FROM information_schema.VIEWS
        WHERE TABLE_SCHEMA = DATABASE()
        ORDER BY TABLE_NAME
      SQL
        name = r.str("name")
        schema.views[name] = View.new(name, Util.strip_sql(r.str("def").gsub(quote(r.str("db")) + ".", "")), false)
      end
    end

    def load_check_constraints(db, schema)
      db.query(<<~SQL).each do |r|
        SELECT tc.TABLE_NAME AS tbl, cc.CONSTRAINT_NAME AS name, cc.CHECK_CLAUSE AS expr
        FROM information_schema.CHECK_CONSTRAINTS cc
        JOIN information_schema.TABLE_CONSTRAINTS tc
          ON tc.CONSTRAINT_SCHEMA = cc.CONSTRAINT_SCHEMA AND tc.CONSTRAINT_NAME = cc.CONSTRAINT_NAME
        WHERE cc.CONSTRAINT_SCHEMA = DATABASE() AND tc.CONSTRAINT_TYPE = 'CHECK'
        ORDER BY tc.TABLE_NAME, cc.CONSTRAINT_NAME
      SQL
        t = schema.tables[r.str("tbl")]
        next if t.nil?

        expr = r.str("expr").strip
        expr = expr[1..-2] if expr.start_with?("(") && expr.end_with?(")") && Util.balanced?(expr[1..-2])
        c = Constraint.new("check", r.str("name"), t.name)
        # MySQL returns the expression with quotes escaped: \' for '.
        c.expression = expr.gsub(/\\'/, "'") # rubocop:disable Style/RedundantRegexpArgument -- Spinel reads a string pattern as a regexp
        t.constraints << c
      end
    end

    def load_foreign_keys(db, schema)
      db.query(<<~SQL).each do |r|
        SELECT rc.CONSTRAINT_NAME AS name, rc.TABLE_NAME AS tbl, rc.REFERENCED_TABLE_NAME AS ref,
               rc.UPDATE_RULE AS on_update, rc.DELETE_RULE AS on_delete,
               k.COLUMN_NAME AS col, k.REFERENCED_COLUMN_NAME AS ref_col
        FROM information_schema.REFERENTIAL_CONSTRAINTS rc
        JOIN information_schema.KEY_COLUMN_USAGE k
          ON k.CONSTRAINT_SCHEMA = rc.CONSTRAINT_SCHEMA AND k.CONSTRAINT_NAME = rc.CONSTRAINT_NAME
         AND k.TABLE_NAME = rc.TABLE_NAME
        WHERE rc.CONSTRAINT_SCHEMA = DATABASE()
        ORDER BY rc.TABLE_NAME, rc.CONSTRAINT_NAME, k.ORDINAL_POSITION
      SQL
        name = r.str("name")
        fk = schema.foreign_keys.find { |f| f.from_table == r.str("tbl") && f.name == name }
        if fk.nil?
          fk = ForeignKey.new(name, r.str("tbl"), r.str("ref"))
          fk.on_update = ACTIONS[r.str("on_update")]
          fk.on_delete = ACTIONS[r.str("on_delete")]
          schema.foreign_keys << fk
        end
        fk.columns << r.str("col")
        fk.primary_key << r.str("ref_col")
      end
    end
  end
end
