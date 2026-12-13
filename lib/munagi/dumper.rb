module Munagi
  # Write a Schema as a Schemafile, in the style of Rails' schema.rb.
  class Dumper
    def initialize(dialect)
      @d = dialect
    end

    def dump(schema)
      parts = []
      parts << schema.extensions.map { |e| "enable_extension #{e.inspect}" }.join("\n") unless schema.extensions.empty?
      parts << enums(schema).join("\n") unless schema.enums.empty?
      schema.table_names.each { |name| parts << dump_table(schema.tables[name]) }
      fks = foreign_keys(schema)
      parts << dump_partitions(schema).join("\n") unless schema.partitions.empty?
      parts << fks.map { |fk| dump_foreign_key(fk) }.join("\n") unless fks.empty?
      view_order(schema).each { |name| parts << dump_view(schema.views[name]) }
      parts.join("\n\n") + "\n"
    end

    # By name, but a partition that is itself partitioned before its own.
    def dump_partitions(schema)
      lines = []
      done = []
      names = schema.partitions.keys.sort
      until names.empty?
        ready = names.find { |n| !names.include?(schema.partitions[n].parent) } || names[0]
        lines << dump_partition(schema.partitions[ready])
        done << ready
        names.delete(ready)
      end
      lines
    end

    def dump_partition(p)
      line = "create_partition #{p.name.inspect}, partition_of: #{p.parent.inspect}, "
      line += p.bound.casecmp?("DEFAULT") ? "default: true" : "for_values: #{p.bound.inspect}"
      line += ", options: #{"PARTITION BY #{p.partition_by}".inspect}" unless p.partition_by.nil?
      line
    end

    # Views by name, but each after the views it mentions, so that the
    # Schemafile creates them in an order that works.
    def view_order(schema)
      names = schema.views.keys.sort
      done = []
      until names.empty?
        ready = names.find do |n|
          names.none? { |o| o != n && schema.views[n].mentions?(o) }
        end
        ready = names[0] if ready.nil?
        done << ready
        names.delete(ready)
      end
      done
    end

    # In the form scenic writes. The definition goes in a <<-SQL heredoc,
    # where backslashes and #{ would be read as Ruby.
    def dump_view(v)
      body = heredoc_escape(v.definition)
      body = body.lines.map { |l| l.strip.empty? ? "\n" : "  #{l.chomp}\n" }.join
      s = "create_view #{v.name.inspect}, #{"materialized: true, " if v.materialized}sql_definition: <<-SQL\n#{body}SQL"
      v.indexes.sort_by(&:name).each { |i| s += "\n" + dump_index(i).sub(/\At\.index /, "add_index #{v.name.inspect}, ") }
      s
    end

    def enums(schema)
      schema.enums.keys.sort.map { |name| "create_enum #{name.inspect}, #{schema.enums[name].inspect}" }
    end

    def foreign_keys(schema)
      schema.foreign_keys.sort_by { |fk| [fk.from_table, fk.to_table, fk.columns.join(","), fk.name] }
    end

    def foreign_keys_of(schema, table)
      foreign_keys(schema).select { |fk| fk.from_table == table }
    end

    def dump_table(t)
      head = ["create_table #{t.name.inspect}"]
      pk_col = nil
      if t.primary_key.empty?
        head << "id: false"
      elsif t.primary_key.length > 1
        head << ("primary_key: [" + t.primary_key.map(&:inspect).join(", ") + "]")
      else
        pk_col = t.column(t.primary_key[0])
        head.concat(primary_key_options(pk_col)) unless pk_col.nil?
      end
      head.concat(@d.table_options(t))
      head << "comment: #{t.comment.inspect}" unless t.comment.nil?
      head << "force: :cascade"

      lines = [head.join(", ") + " do |t|"]
      t.columns.each do |c|
        next if !pk_col.nil? && c.name == pk_col.name

        lines << ("  " + dump_column(c, t))
      end
      t.indexes.sort_by(&:name).each { |i| lines << ("  " + dump_index(i)) }
      checks = t.constraints.select { |c| c.kind == "check" }
      lines.concat(checks.select(&:validate).map { |c| "  t.check_constraint " + check_parts(t, c).join(", ") }.sort)
      lines.concat(t.constraints.select { |c| c.kind == "exclusion" }.map { |c| "  " + dump_exclusion(t, c) }.sort)
      lines.concat(t.constraints.select { |c| c.kind == "unique" }.map { |c| "  " + dump_unique(t, c) }.sort)
      lines << "end"
      lines.concat(checks.reject(&:validate).map { |c| "add_check_constraint #{t.name.inspect}, " + check_parts(t, c).join(", ") }.sort)
      lines.join("\n")
    end

    def dump_exclusion(t, c)
      parts = [c.expression.inspect]
      parts << "where: #{c.where.inspect}" unless c.where.nil?
      parts << "using: :#{c.access_method}" unless c.access_method.nil?
      parts << "deferrable: :#{c.deferrable}" unless c.deferrable.nil?
      parts << "name: #{c.name.inspect}" unless c.name == Util.default_constraint_name("excl", "#{t.name}_#{c.expression}_excl")
      "t.exclusion_constraint " + parts.join(", ")
    end

    def dump_unique(t, c)
      parts = ["[" + c.columns.map(&:inspect).join(", ") + "]"]
      parts << "nulls_not_distinct: true" if c.nulls_not_distinct
      parts << "deferrable: :#{c.deferrable}" unless c.deferrable.nil?
      unless c.name == Util.default_constraint_name("uniq", "#{t.name}_#{c.columns.join("_and_")}_unique")
        parts << "name: #{c.name.inspect}"
      end
      "t.unique_constraint " + parts.join(", ")
    end

    def heredoc_escape(s)
      out = +""
      s.each_char.with_index do |ch, i|
        out << "\\" if ch == "\\" || (ch == "#" && s[i + 1] == "{")
        out << ch
      end
      out
    end

    def check_parts(t, c)
      parts = [c.expression.inspect]
      parts << "name: #{c.name.inspect}" unless c.name == Util.default_constraint_name("chk", "#{t.name}_#{c.expression}_chk")
      parts << "validate: false" unless c.validate
      parts
    end

    def primary_key_options(c)
      opts = []
      opts << "primary_key: #{c.name.inspect}" if c.name != "id"
      dt = @d.from_sql(c.sql_type)
      plain = dt.opts.empty? && dt.suffix.empty?

      if c.serial?
        return opts if dt.type == "bigint" && plain
        return opts << @d.serial_integer_id if dt.type == "integer" && plain
      end

      opts << if dt.type == "column"
                "id: { type: #{c.sql_type.inspect} }"
              elsif plain
                "id: :#{dt.type}"
              else
                "id: { type: :#{dt.type}, #{(dt.opts + dt.suffix).join(", ")} }"
              end
      return opts if c.serial?

      d = c.default
      if d.nil?
        opts << "default: nil" if %w[integer bigint].include?(dt.type)
      elsif !(d.kind == "expr" && d.text == @d.pk_default(dt.type))
        opts << "default: #{d.to_ruby}"
      end
      opts
    end

    def dump_column(c, t)
      dt = @d.from_sql(c.sql_type)
      type = dt.type
      opts = dt.opts.dup
      return dump_virtual(c, t, dt, type, opts) unless c.generated.nil?

      if c.serial?
        type = case type
               when "integer" then "serial"
               when "bigint" then "bigserial"
               else type
               end
      end
      d = c.default
      opts << "default: #{d.to_ruby}" if !d.nil? && !d.serial?
      opts << "null: false" unless c.null
      opts.concat(@d.column_options(c, t))
      opts << "comment: #{c.comment.inspect}" unless c.comment.nil?
      opts.concat(dt.suffix)
      opts << "array: true" if c.array

      line = if !c.enum_type.nil?
               "t.enum #{c.name.inspect}, enum_type: #{c.enum_type.inspect}"
             elsif type == "column"
               "t.column #{c.name.inspect}, #{(dt.raw || c.sql_type).inspect}"
             else
               "t.#{type} #{c.name.inspect}"
             end
      opts.empty? ? line : "#{line}, #{opts.join(", ")}"
    end

    # As Rails writes it: t.virtual "name", type: :string, as: "...", stored: true
    def dump_virtual(c, t, dt, type, type_opts)
      opts = [type == "column" ? "type: #{(dt.raw || c.sql_type).inspect}" : "type: :#{type}"]
      opts.concat(type_opts)
      opts << "null: false" unless c.null
      opts.concat(@d.column_options(c, t))
      opts << "comment: #{c.comment.inspect}" unless c.comment.nil?
      opts.concat(dt.suffix)
      opts << "as: #{c.generated.inspect}"
      opts << "stored: true" if c.stored
      "t.virtual #{c.name.inspect}, #{opts.join(", ")}"
    end

    def dump_index(i)
      cols = i.expression.nil? ? "[" + i.columns.map(&:inspect).join(", ") + "]" : i.expression.inspect
      opts = ["name: #{i.name.inspect}"]
      opts << "unique: true" if i.unique
      opts << ("order: { " + i.orders.keys.map { |k| "#{Util.symbol_key(k)}: :#{i.orders[k]}" }.join(", ") + " }") unless i.orders.empty?
      opts << "where: #{i.where.inspect}" unless i.where.nil?
      opts.concat(@d.index_options(i))
      "t.index #{cols}, #{opts.join(", ")}"
    end

    def dump_foreign_key(fk)
      line = "add_foreign_key #{fk.from_table.inspect}, #{fk.to_table.inspect}"
      opts = []
      if fk.columns != ["#{Util.singularize(fk.to_table)}_id"]
        opts << (if fk.columns.length == 1
                   "column: #{fk.columns[0].inspect}"
                 else
                   "column: [" + fk.columns.map(&:inspect).join(", ") + "]"
                 end)
      end
      if fk.primary_key != ["id"]
        opts << (if fk.primary_key.length == 1
                   "primary_key: #{fk.primary_key[0].inspect}"
                 else
                   "primary_key: [" + fk.primary_key.map(&:inspect).join(", ") + "]"
                 end)
      end
      opts << "name: #{fk.name.inspect}" unless fk.name == Util.default_fk_name(fk.from_table, fk.columns.join("_and_"))
      opts << "on_update: :#{fk.on_update}" unless fk.on_update.nil?
      opts << "on_delete: :#{fk.on_delete}" unless fk.on_delete.nil?
      opts.empty? ? line : "#{line}, #{opts.join(", ")}"
    end
  end
end
