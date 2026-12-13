module Munagi
  # Read the current schema from PostgreSQL.
  class Introspect
    def initialize(pg)
      @pg = pg
    end

    def self.load(pg)
      new(pg).load
    end

    def load
      schema = Schema.new
      load_extensions(schema)
      load_tables(schema)
      load_columns(schema)
      load_primary_keys(schema)
      load_indexes(schema)
      load_foreign_keys(schema)
      schema
    end

    private

    def load_extensions(schema)
      @pg.query("SELECT extname FROM pg_extension ORDER BY extname").each do |r|
        schema.extensions << r.str("extname")
      end
    end

    def load_tables(schema)
      @pg.query(<<~SQL).each do |r|
        SELECT c.relname, obj_description(c.oid, 'pg_class') AS comment
        FROM pg_class c
        WHERE c.relnamespace = current_schema()::regnamespace AND c.relkind IN ('r', 'p')
        ORDER BY c.relname
      SQL
        t = Table.new(r.str("relname"))
        t.comment = r["comment"]
        schema.tables[t.name] = t
      end
    end

    def load_columns(schema)
      @pg.query(<<~SQL).each do |r|
        SELECT c.relname, a.attname,
               format_type(a.atttypid, a.atttypmod) AS type,
               a.attndims > 0 OR t.typcategory = 'A' AS is_array,
               format_type(CASE WHEN t.typcategory = 'A' THEN t.typelem ELSE a.atttypid END, a.atttypmod) AS elem_type,
               a.attnotnull, a.attidentity,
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
        col.null = r.str("attnotnull") != "t"
        col.comment = r["comment"]
        col.default = if r.str("attidentity") != ""
                        Value.new("serial", "")
                      else
                        parse_default(r["default"], is_array)
                      end
        t.columns << col
      end
    end

    def parse_default(d, is_array)
      return nil if d.nil?
      return Value.new("serial", "") if d.match?(/\Anextval\('.*'::regclass\)\z/)
      return nil if d.start_with?("NULL::")
      return Value.new("bool", d) if d == "true" || d == "false"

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

    def load_primary_keys(schema)
      @pg.query(<<~SQL).each do |r|
        SELECT c.relname, a.attname
        FROM pg_index i
        JOIN pg_class c ON c.oid = i.indrelid
        JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = ANY(i.indkey)
        WHERE i.indisprimary AND c.relnamespace = current_schema()::regnamespace
        ORDER BY c.relname, array_position(i.indkey::int2[], a.attnum)
      SQL
        t = schema.tables[r.str("relname")]
        t.primary_key << r.str("attname") unless t.nil?
      end
    end

    def load_indexes(schema)
      @pg.query(<<~SQL).each do |r|
        SELECT c.relname, ic.relname AS name, pg_get_indexdef(i.indexrelid) AS def
        FROM pg_index i
        JOIN pg_class c ON c.oid = i.indrelid
        JOIN pg_class ic ON ic.oid = i.indexrelid
        WHERE NOT i.indisprimary AND c.relnamespace = current_schema()::regnamespace
        ORDER BY c.relname, ic.relname
      SQL
        t = schema.tables[r.str("relname")]
        next if t.nil?

        idx = parse_index(r.str("name"), t.name, r.str("def"))
        if idx.nil?
          Munagi.warn("cannot parse index `#{r.str('name')}` of `#{t.name}`: #{r.str('def')}")
        else
          t.indexes << idx
        end
      end
    end

    def parse_index(name, table, defn)
      m = defn.match(/\ACREATE (UNIQUE )?INDEX \S+ ON \S+ USING (\w+) \(/)
      return nil if m.nil?

      rest = defn[m[0].length..]
      depth = 1
      i = 0
      while i < rest.length && depth > 0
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
        em = elem.match(/\A("(?:[^"]|"")+"|\w+)( DESC)?\z/)
        if em.nil?
          simple = false
          break
        end
        c = Util.unquote_ident(em[1])
        cols << c
        idx.orders[c] = "desc" unless em[2].nil?
      end
      if simple
        idx.columns = cols
      else
        idx.orders = {}
        idx.expression = list
      end
      idx
    end

    ACTIONS = { "CASCADE" => "cascade", "SET NULL" => "nullify", "RESTRICT" => "restrict" }.freeze

    def load_foreign_keys(schema)
      @pg.query(<<~SQL).each do |r|
        SELECT con.conname, c.relname, pg_get_constraintdef(con.oid) AS def
        FROM pg_constraint con
        JOIN pg_class c ON c.oid = con.conrelid
        WHERE con.contype = 'f' AND c.relnamespace = current_schema()::regnamespace
        ORDER BY c.relname, con.conname
      SQL
        defn = r.str("def")
        m = defn.match(/\AFOREIGN KEY \((.+?)\) REFERENCES (.+?)\((.+?)\)(.*)\z/)
        if m.nil?
          Munagi.warn("cannot parse foreign key `#{r.str('conname')}`: #{defn}")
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
