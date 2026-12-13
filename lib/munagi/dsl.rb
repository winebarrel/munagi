module Munagi
  # Keyword options of one DSL call, keyed by name.
  class Opts
    # Where the call is, as "path:line".
    attr_reader :where

    def initialize(where, node)
      @where = where
      @nodes = {}
      return if node.nil?

      i = 0
      while i < node.children.length
        k = node.children[i]
        raise Error, "#{@where}: option keys must be symbols or strings" unless k.literal?

        @nodes[k.text] = node.children[i + 1]
        i += 2
      end
    end

    def has?(key)
      @nodes.key?(key)
    end

    def keys
      @nodes.keys
    end

    def each_key(&)
      @nodes.each_key(&)
    end

    def node(key)
      @nodes[key]
    end

    def str(key)
      n = @nodes[key]
      return nil if n.nil? || (n.kind == "kw" && n.text == "nil")
      raise Error, "#{@where}: `#{key}` must be a string or symbol" unless n.literal?

      n.text
    end

    def int(key)
      n = @nodes[key]
      return nil if n.nil? || (n.kind == "kw" && n.text == "nil")
      raise Error, "#{@where}: `#{key}` must be an integer" unless n.kind == "int"

      n.text.to_i
    end

    def bool(key, default)
      n = @nodes[key]
      return default if n.nil?
      raise Error, "#{@where}: `#{key}` must be true or false" unless n.kind == "kw" && n.text != "nil"

      n.text == "true"
    end

    def truthy?(key)
      n = @nodes[key]
      return false if n.nil?
      return n.text == "true" if n.kind == "kw"

      true
    end

    def strs(key)
      n = @nodes[key]
      return [] if n.nil?
      return [n.text] if n.literal?
      raise Error, "#{@where}: `#{key}` must be a string or an array of strings" unless n.kind == "array"

      n.children.map do |c|
        raise Error, "#{@where}: `#{key}` must be an array of strings" unless c.literal?

        c.text
      end
    end

    def warn_unknown(allowed)
      @nodes.each_key do |k|
        Munagi.warn("#{@where}: option `#{k}` is not supported and ignored") unless allowed.include?(k)
      end
    end
  end

  class DSL
    COLUMN_OPTIONS = %w[limit precision scale null default array comment index unsigned size collation renamed_from].freeze

    def initialize(dialect, plugins = Plugins.new([], dialect.name))
      @d = dialect
      @plugins = plugins
      @sources = []
      @expanding = false
      @schema = Schema.new
      @pending_indexes = []
      @pending_constraints = []
      @loading = []
    end

    def self.load(dialect, path, plugins = Plugins.new([], dialect.name))
      new(dialect, plugins).load_file(path)
    end

    def load_file(path)
      eval_file(path)
      finish
    end

    def load_source(src, path)
      eval_source(src, path)
      finish
    end

    private

    def finish
      @pending_indexes.each do |idx|
        t = @schema.tables[idx.table]
        if t.nil?
          add_view_index(idx)
        else
          add_index_to(t, idx)
        end
      end
      @pending_constraints.each do |c|
        t = @schema.tables[c.table]
        raise Error, "#{c.source}: table `#{c.table}` of constraint `#{c.name}` is not defined" if t.nil?

        add_constraint_to(t, c)
      end
      @schema
    end

    def eval_file(path)
      raise Error, "#{path}: file not found" unless File.exist?(path)

      # The same file may be named by different paths: Schemafile and
      # ./Schemafile.
      full = File.expand_path(path)
      raise Error, "#{path}: circular require" if @loading.include?(full)

      @loading << full
      eval_source(File.read(path), path)
      @loading.pop
    end

    def eval_source(src, path)
      root = parse(src, path)
      @sources << src
      eval_top(root, path)
      @sources.pop
    end

    # A syntax error says its line; label is the file.
    def parse(src, label)
      AST.parse(src)
    rescue Error => e
      raise Error, "#{label}:#{e.message}"
    end

    # What a plugin gives for a statement munagi does not know, parsed;
    # nil when no plugin takes it. What a plugin gives is not expanded
    # again. In a table the statements go in a block of the table's
    # variable, so that `t.string` reads `t` as that variable.
    def expand(n, path, args, var = nil)
      return nil if @expanding || @plugins.empty?

      out = @plugins.expand(args, @sources.last.byteslice(n.start, n.length) || "")
      return nil if out.nil?

      label = "#{where(path, n)}: plugin output"
      return [parse(out, label), out] if var.nil?

      root = parse("expand do |#{var}|; #{out}\nend\n", label)
      [root.children[0].body, out]
    end

    # Evaluate a plugin's output as if it stood in place of n.
    def with_expansion(out)
      @sources << out
      @expanding = true
      yield
    ensure
      @expanding = false
      @sources.pop
    end

    # The SQL type a plugin gives for a column type munagi does not know.
    def plugin_type(type)
      return nil if @expanding || @d.column_types.include?(type)

      t = @plugins.type(type)
      t.nil? ? nil : @d.canonical(t)
    end

    def where(path, node)
      "#{path}:#{node.line}"
    end

    def unsupported(path, node)
      raise Error, "#{where(path, node)}: unsupported syntax: #{node.describe}"
    end

    def eval_top(block, path)
      block.children.each do |n|
        unsupported(path, n) unless n.kind == "call"

        if n.text == "define" && !n.body.nil?
          eval_top(n.body, path)
          next
        end
        unless n.recv.nil?
          root, out = expand(n, path, ["top"])
          unsupported(path, n) if root.nil?
          with_expansion(out) { eval_top(root, "#{where(path, n)}: plugin output") }
          next
        end

        case n.text
        when "create_table" then create_table(n, path)
        when "add_index" then add_index(n, path)
        when "add_check_constraint" then add_check_constraint(n, path)
        when "add_unique_constraint", "add_exclusion_constraint" then add_pg_constraint(n, path)
        when "add_foreign_key" then add_foreign_key(n, path)
        when "enable_extension" then enable_extension(n, path)
        when "create_enum" then create_enum(n, path)
        when "create_view" then create_view(n, path)
        when "create_partition" then create_partition(n, path)
        when "execute" then execute(n, path)
        when "require", "require_relative" then require_file(n, path)
        else
          root, out = expand(n, path, ["top"])
          unsupported(path, n) if root.nil?
          with_expansion(out) { eval_top(root, "#{where(path, n)}: plugin output") }
        end
      end
    end

    # Split arguments into positional ones and the trailing keyword hash.
    def split_args(n)
      args = n.children.dup
      opts = nil
      opts = args.pop if !args.empty? && args.last.kind == "hash"
      [args, opts]
    end

    def arg_str(path, n, arg, what)
      raise Error, "#{where(path, n)}: #{what} must be a string or symbol" if arg.nil? || !arg.literal?

      arg.text
    end

    def require_file(n, path)
      args, = split_args(n)
      name = arg_str(path, n, args[0], "require path")
      base = name.start_with?("/") ? name : File.join(File.dirname(path), name)
      file = File.exist?(base) ? base : "#{base}.rb"
      eval_file(file)
    end

    def enable_extension(n, path)
      args, = split_args(n)
      name = arg_str(path, n, args[0], "extension name")
      @schema.extensions << name unless @schema.extensions.include?(name)
    end

    def create_enum(n, path)
      args, = split_args(n)
      name = arg_str(path, n, args[0], "enum name")
      raise Error, "#{where(path, n)}: enum values are missing" if args.length < 2 || args[1].kind != "array"

      enum_type_sql(name, path, n)
      raise Error, "#{where(path, n)}: enum `#{name}` is already defined" if @schema.enums.key?(name)

      @schema.enums[name] = args[1].children.map { |c| arg_str(path, n, c, "enum value") }
    end

    def enum_type_sql(name, path, n)
      @d.enum_type_sql(name)
    rescue Error => e
      raise Error, "#{where(path, n)}: #{e.message}"
    end

    # t.enum "mood", enum_type: "mood". Rails uses the column name when
    # enum_type is left out.
    def build_enum_column(name, opts, path, n)
      type = opts.str("enum_type") || name
      col = Column.new(name, enum_type_sql(type, path, n))
      col.enum_type = type
      apply_column_options(col, opts, path, n)
      col
    end

    def partition_by(opts)
      m = (opts.str("options") || "").match(/PARTITION BY\s+(.+)\z/im)
      m.nil? ? nil : m[1].strip
    end

    # create_partition "events_2024", partition_of: "events",
    #   for_values: "FROM ('2024-01-01') TO ('2025-01-01')"
    # or default: true for the default partition.
    def create_partition(n, path)
      args, opts_node = split_args(n)
      name = arg_str(path, n, args[0], "partition name")
      raise Error, "#{where(path, n)}: table `#{name}` is already defined" if @schema.partitions.key?(name) || @schema.tables.key?(name)

      opts = Opts.new(where(path, n), opts_node)
      opts.warn_unknown(%w[partition_of for_values default options])
      parent = opts.str("partition_of")
      raise Error, "#{where(path, n)}: `partition_of` is missing" if parent.nil?

      bound = opts.bool("default", false) ? "DEFAULT" : opts.str("for_values")
      raise Error, "#{where(path, n)}: `for_values` or `default: true` is needed" if bound.nil?

      p = Partition.new(name, parent, Util.squish(bound))
      p.partition_by = partition_by(opts)
      begin
        @d.create_partition(p)
      rescue Error => e
        raise Error, "#{where(path, n)}: #{e.message}"
      end
      p.source = where(path, n)
      @schema.partitions[name] = p
    end

    # create_view "name", sql_definition: <<-SQL ... SQL, as scenic writes it.
    def create_view(n, path)
      args, opts_node = split_args(n)
      name = arg_str(path, n, args[0], "view name")
      raise Error, "#{where(path, n)}: view `#{name}` is already defined" if @schema.views.key?(name)

      opts = Opts.new(where(path, n), opts_node)
      opts.warn_unknown(%w[sql_definition materialized version])
      sql = opts.str("sql_definition")
      raise Error, "#{where(path, n)}: `sql_definition` is missing" if sql.nil?

      view = View.new(name, Util.strip_sql(sql), opts.bool("materialized", false))
      if view.materialized && !@d.supports_materialized_view?
        raise Error, "#{where(path, n)}: materialized views are not supported on #{@d.name}"
      end

      view.source = where(path, n)
      @schema.views[name] = view
    end

    def execute(n, path)
      raise Error, "#{where(path, n)}: execute with a condition block is not supported" unless n.body.nil?

      args, = split_args(n)
      @schema.executes << arg_str(path, n, args[0], "SQL")
      @schema.execute_sources << where(path, n)
    end

    def create_table(n, path)
      args, opts_node = split_args(n)
      name = arg_str(path, n, args[0], "table name")
      raise Error, "#{where(path, n)}: table `#{name}` is already defined" if @schema.tables.key?(name)

      opts = Opts.new(where(path, n), opts_node)
      opts.warn_unknown(%w[id primary_key force comment default options if_not_exists limit charset collation unsigned
                           renamed_from])
      table = Table.new(name)
      table.source = where(path, n)
      table.renamed_from = opts.str("renamed_from")
      table.comment = opts.str("comment")
      table.charset = opts.str("charset")
      table.collation = opts.str("collation")
      engine = (opts.str("options") || "").match(/ENGINE\s*=\s*(\w+)/i)
      table.engine = engine[1] unless engine.nil?
      table.partition_by = partition_by(opts)
      primary_key(table, opts, path, n)
      eval_table_body(table, n.body, path) unless n.body.nil?
      table.primary_key.each do |pk|
        col = table.column(pk)
        raise Error, "#{where(path, n)}: primary key column `#{pk}` of `#{name}` is not defined" if col.nil?

        col.null = false
      end
      @schema.tables[name] = table
    end

    def primary_key(table, opts, path, n)
      pk_node = opts.node("primary_key")
      if !pk_node.nil? && pk_node.kind == "array"
        table.primary_key = opts.strs("primary_key")
        return
      end

      id = opts.node("id")
      if !id.nil? && id.kind == "kw" && id.text == "false"
        pk = opts.str("primary_key")
        table.primary_key = [pk] unless pk.nil?
        return
      end

      type = @d.default_pk_type
      tspec = opts
      unless id.nil?
        if id.literal?
          type = id.text
        elsif id.kind == "hash"
          tspec = Opts.new(where(path, n), id)
          type = tspec.str("type") || @d.default_pk_type
        elsif !(id.kind == "kw" && id.text == "true")
          raise Error, "#{where(path, n)}: `id` must be false, a type or a hash"
        end
      end

      serial = false
      if %w[serial bigserial].include?(type)
        serial = true
        type = type == "serial" ? "integer" : "bigint"
      elsif %w[integer bigint primary_key].include?(type) && !tspec.has?("default")
        serial = true
        type = "bigint" if type == "primary_key"
      end

      sql = if @d.column_types.include?(type)
              to_sql(type_spec(type, tspec), path, n)
            else
              plugin_type(type) || @d.canonical(type)
            end
      col = Column.new(opts.str("primary_key") || "id", sql)
      col.source = where(path, n)
      col.null = false
      if serial
        col.default = Value.new("serial", "")
      elsif tspec.has?("default")
        col.default = value(tspec.node("default"), path, n)
      elsif !@d.pk_default(type).nil?
        col.default = Value.new("expr", @d.pk_default(type))
      end
      table.columns << col
      table.primary_key = [col.name]
    end

    def eval_table_body(table, body, path)
      body.children.each do |n|
        unsupported(path, n) unless n.kind == "call" && !n.recv.nil? && n.recv.kind == "lvar"
        args, opts_node = split_args(n)
        opts = Opts.new(where(path, n), opts_node)

        case n.text
        when "check_constraint"
          add_constraint_to(table, build_check(table.name, arg_str(path, n, args[0], "expression"), opts))
        when "unique_constraint"
          add_constraint_to(table, build_unique(table.name, args[0], opts, path, n))
        when "exclusion_constraint"
          add_constraint_to(table, build_exclusion(table.name, arg_str(path, n, args[0], "expression"), opts, path, n))
        when "index"
          idx = build_index(table.name, args[0], opts, path, n)
          add_index_to(table, idx)
        when "timestamps"
          opts.warn_unknown(%w[null precision default])
          %w[created_at updated_at].each do |c|
            col = build_column(c, "datetime", opts, path, n)
            col.null = opts.bool("null", false)
            add_column_to(table, col, path, n)
          end
        when "references", "belongs_to"
          args.each { |a| references(table, arg_str(path, n, a, "reference name"), opts, path, n) }
        when "enum"
          raise Error, "#{where(path, n)}: column name is missing" if args.empty?

          opts.warn_unknown(COLUMN_OPTIONS + ["enum_type"])
          args.each do |a|
            col = build_enum_column(arg_str(path, n, a, "column name"), opts, path, n)
            add_column_to(table, col, path, n)
            column_index(table, col, opts, path, n)
          end
        when "virtual"
          virtual_columns(table, args, opts, path, n)
        when "column"
          name = arg_str(path, n, args[0], "column name")
          type = arg_str(path, n, args[1], "column type")
          opts.warn_unknown(COLUMN_OPTIONS)
          col = if @d.column_types.include?(type)
                  build_column(name, type, opts, path, n)
                else
                  build_raw_column(name, type, opts, path, n)
                end
          add_column_to(table, col, path, n)
          column_index(table, col, opts, path, n)
        else
          sql = @d.column_types.include?(n.text) ? nil : plugin_type(n.text)
          if !@d.column_types.include?(n.text) && sql.nil?
            root, out = expand(n, path, ["table", table.name], n.recv.text)
            unsupported(path, n) if root.nil?
            with_expansion(out) { eval_table_body(table, root, "#{where(path, n)}: plugin output") }
            next
          end
          raise Error, "#{where(path, n)}: column name is missing" if args.empty?

          opts.warn_unknown(COLUMN_OPTIONS)
          args.each do |a|
            name = arg_str(path, n, a, "column name")
            col = sql.nil? ? build_column(name, n.text, opts, path, n) : build_raw_column(name, sql, opts, path, n)
            add_column_to(table, col, path, n)
            column_index(table, col, opts, path, n)
          end
        end
      end
    end

    # t.virtual "name", type: :string, as: "expression", stored: true
    def virtual_columns(table, args, opts, path, n)
      raise Error, "#{where(path, n)}: column name is missing" if args.empty?

      opts.warn_unknown(COLUMN_OPTIONS + %w[type as stored])
      type = opts.str("type")
      raise Error, "#{where(path, n)}: a virtual column needs `type`" if type.nil?

      expression = opts.str("as")
      raise Error, "#{where(path, n)}: a virtual column needs `as`" if expression.nil?

      args.each do |a|
        name = arg_str(path, n, a, "column name")
        col = if @d.column_types.include?(type)
                build_column(name, type, opts, path, n)
              else
                build_raw_column(name, type, opts, path, n)
              end
        col.generated = expression
        col.stored = opts.bool("stored", false)
        add_column_to(table, col, path, n)
        column_index(table, col, opts, path, n)
      end
    end

    def add_column_to(table, col, path, n)
      raise Error, "#{where(path, n)}: column `#{col.name}` of `#{table.name}` is already defined" unless table.column(col.name).nil?

      col.source = where(path, n)
      table.columns << col
    end

    def add_index_to(table, idx)
      raise Error, "#{idx.source}: index `#{idx.name}` of `#{table.name}` is already defined" unless table.index(idx.name).nil?

      table.indexes << idx
    end

    # add_index on a materialized view, as Rails writes it after the view.
    def add_view_index(idx)
      v = @schema.views[idx.table]
      raise Error, "#{idx.source}: table `#{idx.table}` of index `#{idx.name}` is not defined" if v.nil?
      raise Error, "#{idx.source}: `#{idx.table}` is a view; only materialized views have indexes" unless v.materialized
      raise Error, "#{idx.source}: index `#{idx.name}` of `#{v.name}` is already defined" unless v.index(idx.name).nil?

      v.indexes << idx
    end

    def add_constraint_to(table, con)
      raise Error, "#{con.source}: constraint `#{con.name}` of `#{table.name}` is already defined" unless table.constraint(con.name).nil?

      table.constraints << con
    end

    def build_check(table, expression, opts)
      opts.warn_unknown(%w[name validate])
      name = opts.str("name") || Util.default_constraint_name("chk", "#{table}_#{expression}_chk")
      con = Constraint.new("check", name, table)
      con.source = opts.where
      con.expression = expression
      con.validate = opts.bool("validate", true)
      con
    end

    def add_check_constraint(n, path)
      args, opts_node = split_args(n)
      table = arg_str(path, n, args[0], "table name")
      expression = arg_str(path, n, args[1], "expression")
      @pending_constraints << build_check(table, expression, Opts.new(where(path, n), opts_node))
    end

    # add_unique_constraint "t", ["a"] and add_exclusion_constraint "t", "expr"
    def add_pg_constraint(n, path)
      args, opts_node = split_args(n)
      table = arg_str(path, n, args[0], "table name")
      opts = Opts.new(where(path, n), opts_node)
      @pending_constraints << if n.text == "add_unique_constraint"
                                build_unique(table, args[1], opts, path, n)
                              else
                                build_exclusion(table, arg_str(path, n, args[1], "expression"), opts, path, n)
                              end
    end

    def build_unique(table, cols_node, opts, path, n)
      check_constraint_kind("unique", path, n)
      raise Error, "#{where(path, n)}: columns are missing" if cols_node.nil?

      opts.warn_unknown(%w[name deferrable nulls_not_distinct])
      cols = if cols_node.kind == "array"
               cols_node.children.map { |c| arg_str(path, n, c, "column name") }
             else
               [arg_str(path, n, cols_node, "column name")]
             end
      name = opts.str("name") || Util.default_constraint_name("uniq", "#{table}_#{cols.join("_and_")}_unique")
      con = Constraint.new("unique", name, table)
      con.source = opts.where
      con.columns = cols
      con.nulls_not_distinct = opts.bool("nulls_not_distinct", false)
      con.deferrable = deferrable(opts, path, n)
      con
    end

    def build_exclusion(table, expression, opts, path, n)
      check_constraint_kind("exclusion", path, n)
      opts.warn_unknown(%w[name using where deferrable])
      name = opts.str("name") || Util.default_constraint_name("excl", "#{table}_#{expression}_excl")
      con = Constraint.new("exclusion", name, table)
      con.source = opts.where
      con.expression = expression
      con.access_method = opts.str("using")
      con.where = opts.str("where")
      con.deferrable = deferrable(opts, path, n)
      con
    end

    def check_constraint_kind(kind, path, n)
      return if @d.supports_constraint?(kind)

      raise Error, "#{where(path, n)}: #{kind} constraints are not supported on #{@d.name}; use a unique index"
    end

    # deferrable: :immediate or :deferred; false or nil for none.
    def deferrable(opts, path, n)
      d = opts.node("deferrable")
      return nil if d.nil? || (d.kind == "kw" && d.text != "true")
      return d.text if d.literal? && %w[immediate deferred].include?(d.text)

      raise Error, "#{where(path, n)}: `deferrable` must be :immediate, :deferred or false"
    end

    def column_index(table, col, opts, path, n)
      return unless opts.truthy?("index")

      iopts = opts.node("index").kind == "hash" ? Opts.new(where(path, n), opts.node("index")) : Opts.new(where(path, n), nil)
      add_index_to(table, build_index(table.name, Node.new("str", col.name, n.line, []), iopts, path, n))
    end

    def build_column(name, type, opts, path, n)
      serial = false
      if %w[serial bigserial].include?(type)
        serial = true
        type = type == "serial" ? "integer" : "bigint"
      end

      col = Column.new(name, to_sql(type_spec(type, opts), path, n))
      apply_column_options(col, opts, path, n)
      if serial
        col.default = Value.new("serial", "")
        # A serial column is NOT NULL, as PostgreSQL makes it.
        col.null = opts.bool("null", false)
      end
      col
    end

    def type_spec(type, opts)
      spec = TypeSpec.new(type)
      spec.limit = opts.int("limit")
      if opts.has?("precision")
        pn = opts.node("precision")
        spec.precision = pn.kind == "kw" && pn.text == "nil" ? nil : opts.int("precision")
      end
      spec.scale = opts.int("scale")
      spec.unsigned = opts.bool("unsigned", false)
      spec.size = opts.str("size")
      spec
    end

    def to_sql(spec, path, n)
      @d.to_sql(spec)
    rescue Error => e
      sql = plugin_type(spec.type)
      raise Error, "#{where(path, n)}: #{e.message}" if sql.nil?

      sql
    end

    def build_raw_column(name, sql, opts, path, n)
      col = Column.new(name, @d.canonical(sql))
      apply_column_options(col, opts, path, n)
      col
    end

    def apply_column_options(col, opts, path, n)
      col.array = opts.bool("array", false)
      col.null = opts.bool("null", true)
      col.comment = opts.str("comment")
      col.collation = opts.str("collation")
      col.renamed_from = opts.str("renamed_from")
      col.default = default_value(col, opts.node("default"), path, n) if opts.has?("default")
    end

    # Rails writes the default of a json or jsonb column as a Ruby hash or
    # array, such as `default: {}`. It is kept as JSON text in the layout
    # the database prints it in: jsonb orders the keys of an object by
    # length, then bytes.
    def default_value(col, node, path, n)
      if %w[json jsonb].include?(col.sql_type) && !col.array && %w[hash array].include?(node.kind)
        return Value.new("str", json_text(node, col.sql_type == "jsonb", path, n))
      end

      v = value(node, path, n)
      if !v.nil? && v.kind == "array" && !@d.supports_array_default?
        raise Error, "#{where(path, n)}: array defaults are not supported on #{@d.name}"
      end

      v
    end

    def json_text(node, jsonb, path, n)
      case node.kind
      when "str", "sym" then json_string(node.text)
      when "int", "float" then node.text
      when "kw" then node.text == "nil" ? "null" : node.text
      when "array" then "[" + node.children.map { |c| json_text(c, jsonb, path, n) }.join(", ") + "]"
      when "hash"
        keys = []
        values = []
        i = 0
        while i < node.children.length
          k = node.children[i]
          raise Error, "#{where(path, n)}: a JSON object key must be a string" unless k.literal?

          keys << k.text
          values << json_text(node.children[i + 1], jsonb, path, n)
          i += 2
        end
        order = (0...keys.length).to_a
        order = order.sort { |a, b| jsonb_key_cmp(keys[a], keys[b]) } if jsonb
        "{" + order.map { |j| json_string(keys[j]) + ": " + values[j] }.join(", ") + "}"
      else
        raise Error, "#{where(path, n)}: unsupported JSON default: #{node.describe}"
      end
    end

    def jsonb_key_cmp(a, b)
      a.bytesize == b.bytesize ? a <=> b : a.bytesize <=> b.bytesize
    end

    def json_string(s)
      out = +"\""
      s.each_char do |c|
        out << case c
               when "\"" then "\\\""
               when "\\" then "\\\\"
               when "\n" then "\\n"
               when "\t" then "\\t"
               when "\r" then "\\r"
               else c
               end
      end
      out << "\""
      out
    end

    def value(node, path, n)
      case node.kind
      when "str", "sym" then Value.new("str", node.text)
      when "int" then Value.new("int", node.text.to_i.to_s)
      when "float" then Value.new("float", node.text)
      when "kw"
        return nil if node.text == "nil"

        Value.new("bool", node.text)
      when "lambda"
        body = node.children[0]
        raise Error, "#{where(path, n)}: a default lambda must return a string" unless body.kind == "str"

        Value.new("expr", body.text)
      when "array"
        items = node.children.map do |c|
          raise Error, "#{where(path, n)}: unsupported array default" unless c.literal? || c.kind == "int" || c.kind == "float"

          c.text
        end
        Value.new("array", "", items)
      else
        raise Error, "#{where(path, n)}: unsupported default: #{node.describe}"
      end
    end

    def references(table, name, opts, path, n)
      opts.warn_unknown(%w[type polymorphic index foreign_key null default comment limit unsigned])
      if opts.bool("polymorphic", false)
        tcol = Column.new("#{name}_type", to_sql(TypeSpec.new("string"), path, n))
        tcol.null = opts.bool("null", true)
        add_column_to(table, tcol, path, n)
      end
      spec = TypeSpec.new(opts.str("type") || @d.default_pk_type)
      spec.limit = opts.int("limit")
      spec.unsigned = opts.bool("unsigned", false)
      col = Column.new("#{name}_id", to_sql(spec, path, n))
      col.null = opts.bool("null", true)
      col.comment = opts.str("comment")
      col.default = value(opts.node("default"), path, n) if opts.has?("default")
      add_column_to(table, col, path, n)

      if !opts.has?("index") || opts.truthy?("index")
        cols = opts.bool("polymorphic", false) ? ["#{name}_type", col.name] : [col.name]
        iopts = if opts.has?("index") && opts.node("index").kind == "hash"
                  Opts.new(where(path, n), opts.node("index"))
                else
                  Opts.new(where(path, n), nil)
                end
        arr = Node.new("array", "", n.line, cols.map { |c| Node.new("str", c, n.line, []) })
        add_index_to(table, build_index(table.name, arr, iopts, path, n))
      end

      return unless opts.truthy?("foreign_key")

      to_table = Util.pluralize(name)
      fk_opts = Opts.new(where(path, n), nil)
      if opts.node("foreign_key").kind == "hash"
        fk_opts = Opts.new(where(path, n), opts.node("foreign_key"))
        to_table = fk_opts.str("to_table") || to_table
      end
      fk = ForeignKey.new(fk_opts.str("name") || default_fk_name(table.name, col.name), table.name, to_table)
      fk.columns = [col.name]
      fk.primary_key = fk_opts.has?("primary_key") ? fk_opts.strs("primary_key") : ["id"]
      fk.on_delete = action(fk_opts.str("on_delete"), path, n)
      fk.on_update = action(fk_opts.str("on_update"), path, n)
      add_fk(fk, path, n)
    end

    def build_index(table, cols, opts, path, n)
      allowed = %w[name unique using where order length type]
      allowed << "opclass" if @d.supports_opclass?
      opts.warn_unknown(allowed)
      raise Error, "#{where(path, n)}: index columns are missing" if cols.nil?

      columns = []
      expression = nil
      if cols.kind == "array"
        columns = cols.children.map { |c| arg_str(path, n, c, "index column") }
      elsif cols.literal? && cols.text.match?(/\A\w+\z/)
        columns = [cols.text]
      elsif cols.literal?
        expression = cols.text
      else
        raise Error, "#{where(path, n)}: index columns must be a string or an array"
      end

      name = opts.str("name")
      if name.nil?
        raise Error, "#{where(path, n)}: an expression index needs `name`" unless expression.nil?

        name = "index_#{table}_on_#{columns.join("_and_")}"
      end

      idx = Index.new(name, table)
      idx.source = opts.where
      idx.columns = columns
      idx.expression = expression
      idx.unique = opts.bool("unique", false)
      idx.access_method = opts.str("using") || "btree"
      idx.where = opts.str("where")
      idx.index_type = opts.str("type")

      len = opts.node("length")
      unless len.nil?
        if len.kind == "int"
          columns.each { |c| idx.lengths[c] = len.text.to_i }
        elsif len.kind == "hash"
          lo = Opts.new(where(path, n), len)
          lo.each_key { |k| idx.lengths[k] = lo.int(k) || 0 }
        else
          raise Error, "#{where(path, n)}: `length` must be an integer or a hash"
        end
      end

      index_opclasses(idx, opts.node("opclass"), path, n)

      order = opts.node("order")
      unless order.nil?
        if order.literal?
          columns.each { |c| idx.orders[c] = order.text.downcase } if order.text.downcase == "desc"
        elsif order.kind == "hash"
          oo = Opts.new(where(path, n), order)
          oo.each_key do |k|
            v = (oo.str(k) || "").downcase
            idx.orders[k] = v if v == "desc"
          end
        end
      end
      idx
    end

    # opclass: :name for every column, or opclass: { column: :name }.
    def index_opclasses(idx, node, path, n)
      return if node.nil? || !@d.supports_opclass?

      if node.literal?
        idx.columns.each { |c| idx.opclasses[c] = node.text }
      elsif node.kind == "hash"
        oo = Opts.new(where(path, n), node)
        oo.each_key { |k| idx.opclasses[k] = oo.str(k) || "" }
      else
        raise Error, "#{where(path, n)}: `opclass` must be a symbol or a hash"
      end
    end

    def add_index(n, path)
      args, opts_node = split_args(n)
      table = arg_str(path, n, args[0], "table name")
      @pending_indexes << build_index(table, args[1], Opts.new(where(path, n), opts_node), path, n)
    end

    def add_foreign_key(n, path)
      args, opts_node = split_args(n)
      from = arg_str(path, n, args[0], "table name")
      to = arg_str(path, n, args[1], "table name")
      opts = Opts.new(where(path, n), opts_node)
      opts.warn_unknown(%w[column primary_key name on_delete on_update])
      columns = opts.has?("column") ? opts.strs("column") : ["#{Util.singularize(to)}_id"]
      fk = ForeignKey.new(opts.str("name") || default_fk_name(from, columns.join("_and_")), from, to)
      fk.columns = columns
      fk.primary_key = opts.has?("primary_key") ? opts.strs("primary_key") : ["id"]
      fk.on_delete = action(opts.str("on_delete"), path, n)
      fk.on_update = action(opts.str("on_update"), path, n)
      add_fk(fk, path, n)
    end

    def add_fk(fk, path, n)
      if @schema.foreign_keys.any? { |f| f.from_table == fk.from_table && f.name == fk.name }
        raise Error, "#{where(path, n)}: foreign key `#{fk.name}` of `#{fk.from_table}` is already defined"
      end

      fk.source = where(path, n)
      @schema.foreign_keys << fk
    end

    def action(v, path, n)
      return nil if v.nil?
      return v if %w[cascade nullify restrict].include?(v)

      raise Error, "#{where(path, n)}: unknown foreign key action: #{v}"
    end

    def default_fk_name(table, column)
      Util.default_fk_name(table, column)
    end
  end
end
