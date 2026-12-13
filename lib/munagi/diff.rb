module Munagi
  # Compute the SQL statements that turn `from` (usually the database)
  # into `to` (usually the Schemafile). origins gives, for each statement,
  # where the Schemafile asks for it, or nil.
  class Diff
    attr_reader :origins

    def initialize(dialect, from, to, drop_table)
      @d = dialect
      @from = from
      @to = to
      @drop_table = drop_table
      @sqls = []
      @origins = []
    end

    def self.statements(dialect, from, to, drop_table)
      new(dialect, from, to, drop_table).statements
    end

    def statements
      renames
      # Rails 8.1 writes an extension outside the current schema with its
      # schema, as in "pg_catalog.plpgsql". The name alone tells whether it
      # is installed.
      installed = @from.extensions.map { |e| e.split(".").last }
      @to.extensions.each { |e| emit(@d.create_extension(e)) unless installed.include?(e.split(".").last) }

      @to.enums.keys.sort.each do |name|
        cur = @from.enums[name]
        if cur.nil?
          emit(@d.create_enum(name, @to.enums[name]))
        else
          alter_enum(name, cur, @to.enums[name])
        end
      end

      dropped = @drop_table ? @from.table_names.reject { |n| @to.tables.key?(n) } : []

      changed_views = @to.views.keys.select { |n| !@from.views[n].nil? && !@from.views[n].same?(@to.views[n]) }
      dropped_views = @drop_table ? @from.views.keys.reject { |n| @to.views.key?(n) } : []
      add_dependent_views(changed_views, dropped_views)
      view_drop_order(changed_views + dropped_views).each { |n| emit(@d.drop_view(@from.views[n])) }

      @from.foreign_keys.each do |fk|
        next unless @to.tables.key?(fk.from_table) || dropped.include?(fk.from_table)

        other = find_fk(@to, fk)
        next if !other.nil? && other.same?(fk)

        emit(@d.drop_foreign_key(fk))
      end

      @to.table_names.each do |name|
        t = @to.tables[name]
        cur = @from.tables[name]
        if cur.nil?
          emit(@d.create_table(t), t.source)
          t.indexes.each { |i| emit(@d.create_index(i), i.source) }
        else
          alter_table(cur, t)
        end
      end

      partitions
      dropped_partitions = @drop_table ? @from.partitions.keys.reject { |n| @to.partitions.key?(n) } : []
      # Dropping a partitioned partition drops its partitions with it.
      dropped_partitions.reverse.each do |n|
        emit(@d.drop_table(n)) unless dropped_partitions.include?(@from.partitions[n].parent)
      end
      dropped.each { |n| emit(@d.drop_table(n)) }
      drop_enums if @drop_table

      @to.foreign_keys.each do |fk|
        other = find_fk(@from, fk)
        next if !other.nil? && other.same?(fk)

        emit(@d.add_foreign_key(fk), fk.source)
      end

      @to.views.each_key do |n|
        v = @to.views[n]
        if !@from.views.key?(n) || changed_views.include?(n)
          emit(@d.create_view(v), v.source)
          v.indexes.each { |i| emit(@d.create_index(i), i.source) }
        else
          view_indexes(@from.views[n], v)
        end
      end

      @sqls
    end

    private

    def emit(sqls, origin = nil)
      sqls.each do |s|
        @sqls << s
        @origins << origin
      end
    end

    # renamed_from: rename what the database has under the old name, then
    # compare as if it had always had the new one. Nothing happens when the
    # new name is there already, which is the state after the rename.
    def renames
      @to.table_names.each do |name|
        rename_table(name, @to.tables[name].renamed_from)
        rename_columns(name)
      end
    end

    def rename_table(name, old)
      return if old.nil? || !@from.tables.key?(old)

      if @from.tables.key?(name)
        Munagi.warn("`#{name}` is renamed from `#{old}`, but both tables exist; the rename is skipped")
        return
      end
      emit(@d.rename_table(old, name), @to.tables[name].source)
      @from.rename_table(old, name)
    end

    def rename_columns(name)
      cur = @from.tables[name]
      return if cur.nil?

      @to.tables[name].columns.each do |c|
        old = c.renamed_from
        next if old.nil? || cur.column(old).nil?

        unless cur.column(c.name).nil?
          Munagi.warn("`#{name}.#{c.name}` is renamed from `#{old}`, but both columns exist; the rename is skipped")
          next
        end
        emit(@d.rename_column(name, old, c.name), c.source)
        @from.rename_column(name, old, c.name)
      end
    end

    # PostgreSQL can add enum values anywhere but cannot remove or reorder
    # them, so only additions are made.
    def alter_enum(name, cur, to)
      return if cur == to

      kept = to.select { |v| cur.include?(v) }
      if kept != cur
        Munagi.warn("enum `#{name}` differs, but munagi only adds values to an enum: #{cur.inspect} -> #{to.inspect}")
        return
      end

      to.each_with_index do |v, i|
        next if cur.include?(v)

        emit(if i.positive?
               @d.add_enum_value(name, v, "AFTER", to[i - 1])
             else
               @d.add_enum_value(name, v, "BEFORE", cur.empty? ? nil : cur[0])
             end)
      end
    end

    # With --drop-table, an enum the Schemafile no longer has is dropped
    # unless a table that stays still uses it.
    def drop_enums
      (@from.enums.keys - @to.enums.keys).sort.each do |name|
        # The tables that stay are those of the Schemafile.
        users = @to.table_names.map { |n| @to.tables[n] }.select { |t| t.columns.any? { |c| c.enum_type == name } }
        if users.empty?
          emit(@d.drop_enum(name))
        else
          Munagi.warn("enum `#{name}` is not in the Schemafile, but `#{users[0].name}` uses it")
        end
      end
    end

    # New partitions are created in Schemafile order, so a partition that is
    # itself partitioned comes before its own partitions. A partition is not
    # moved or given other bounds: that is only warned about.
    def partitions
      @to.partitions.each_key do |name|
        p = @to.partitions[name]
        cur = @from.partitions[name]
        if cur.nil?
          emit(@d.create_partition(p), p.source)
        elsif cur.parent != p.parent || !@d.same_partitioning?(cur.bound, p.bound) ||
              !@d.same_partitioning?(cur.partition_by, p.partition_by)
          Munagi.warn("partition `#{name}` differs, but munagi does not change partitions")
        end
      end
    end

    # A view that uses one being dropped has to go too, and comes back with
    # the definition in the Schemafile.
    def add_dependent_views(changed, dropped)
      loop do
        gone = changed + dropped
        more = @to.views.keys.select do |n|
          !gone.include?(n) && @from.views.key?(n) && gone.any? { |g| @from.views[n].mentions?(g) }
        end
        break if more.empty?

        changed.concat(more)
      end
    end

    # Drop a view before the views it uses: the reverse of the Schemafile
    # order, which creates a view after the views it uses.
    def view_drop_order(names)
      order = @to.views.keys + @from.views.keys.reject { |n| @to.views.key?(n) }
      order.reverse.select { |n| names.include?(n) }
    end

    # The indexes of a materialized view that stays.
    def view_indexes(cur, v)
      cur.indexes.each do |i|
        other = v.index(i.name)
        emit(@d.drop_index(i), v.source) if other.nil? || !@d.same_index?(i, other)
      end
      v.indexes.each do |i|
        other = cur.index(i.name)
        emit(@d.create_index(i), i.source) if other.nil? || !@d.same_index?(other, i)
      end
    end

    def find_fk(schema, fk)
      schema.foreign_keys.find { |f| f.from_table == fk.from_table && f.name == fk.name }
    end

    def alter_table(cur, t)
      pk_changed = cur.primary_key != t.primary_key ||
                   t.primary_key.any? { |c| !same_pk_column?(cur.column(c), t.column(c)) }
      change_pk = pk_changed && @d.allow_pk_change
      Munagi.warn("primary key of `#{t.name}` differs; use --allow-pk-change to change it") if pk_changed && !change_pk
      pk_cols = pk_changed ? (cur.primary_key + t.primary_key).uniq : []
      pk_sqls = []
      # A column whose generation changes is dropped and added again, and
      # so are the indexes on it.
      regenerated = t.columns.select { |c| !cur.column(c.name).nil? && !@d.same_generated?(cur.column(c.name), c) }.map(&:name)

      unless @d.same_partitioning?(cur.partition_by, t.partition_by)
        Munagi.warn("partitioning of `#{t.name}` differs, but munagi does not change partitioning")
      end

      opt = @d.table_options_differ(cur, t)
      Munagi.warn("table option `#{opt}` of `#{t.name}` differs, but munagi does not change table options") unless opt.nil?

      added = []
      cur.constraints.each do |c|
        other = t.constraint(c.name)
        sqls = other.nil? ? nil : @d.change_constraint(t, c, other)
        if sqls.nil?
          emit(@d.drop_constraint(t, c), other.nil? ? t.source : other.source)
          added << other unless other.nil?
        else
          emit(sqls, other.source)
        end
      end
      t.constraints.each { |c| added << c if cur.constraint(c.name).nil? }

      cur.indexes.each do |i|
        other = t.index(i.name)
        next if other.nil? && @d.implicit_index?(i, @to)

        next unless other.nil? || !@d.same_index?(i, other) || uses_column?(i, regenerated)

        emit(@d.drop_index(i), other.nil? ? t.source : other.source)
      end

      t.columns.each do |c|
        in_pk = pk_cols.include?(c.name)
        next if in_pk && !change_pk

        old = cur.column(c.name)
        sqls = if old.nil?
                 @d.add_column(t, c)
               elsif regenerated.include?(c.name)
                 @d.drop_column(t, old) + @d.add_column(t, c)
               elsif !@d.same_column?(old, c)
                 @d.alter_column(t, old, c)
               else
                 []
               end
        in_pk ? pk_sqls.concat(sqls) : emit(sqls, c.source)
      end

      cur.columns.each do |c|
        in_pk = pk_cols.include?(c.name)
        next if in_pk && !change_pk
        next unless t.column(c.name).nil?

        in_pk ? pk_sqls.concat(@d.drop_column(t, c)) : emit(@d.drop_column(t, c), t.source)
      end
      if change_pk
        # Keep the key itself when only its columns change, so that foreign keys
        # that refer to it need not be dropped.
        emit(cur.primary_key == t.primary_key ? pk_sqls : @d.change_primary_key(cur, t, pk_sqls), t.source)
      end

      t.indexes.each do |i|
        other = cur.index(i.name)
        emit(@d.create_index(i), i.source) if other.nil? || !@d.same_index?(other, i) || uses_column?(i, regenerated)
      end

      added.each { |c| emit(@d.add_constraint(t, c), c.source) }

      emit(@d.table_comment(t), t.source) if cur.comment != t.comment
    end

    def uses_column?(i, names)
      return false if names.empty?
      return names.any? { |n| i.expression.match?(/\b#{Regexp.escape(n)}\b/) } unless i.expression.nil?

      i.columns.any? { |c| names.include?(c) }
    end

    def same_pk_column?(a, b)
      return false if a.nil? || b.nil?

      @d.same_type?(a, b) && @d.same_default?(a, b)
    end
  end
end
