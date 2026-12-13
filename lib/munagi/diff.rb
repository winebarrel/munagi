module Munagi
  # Compute the SQL statements that turn `from` (usually the database)
  # into `to` (usually the Schemafile).
  class Diff
    def initialize(dialect, from, to, drop_table)
      @d = dialect
      @from = from
      @to = to
      @drop_table = drop_table
      @sqls = []
    end

    def self.statements(dialect, from, to, drop_table)
      new(dialect, from, to, drop_table).statements
    end

    def statements
      (@to.extensions - @from.extensions).each { |e| @sqls.concat(@d.create_extension(e)) }

      dropped = @drop_table ? @from.table_names.reject { |n| @to.tables.key?(n) } : []

      @from.foreign_keys.each do |fk|
        next unless @to.tables.key?(fk.from_table) || dropped.include?(fk.from_table)

        other = find_fk(@to, fk)
        next if !other.nil? && other.same?(fk)

        @sqls.concat(@d.drop_foreign_key(fk))
      end

      @to.table_names.each do |name|
        t = @to.tables[name]
        cur = @from.tables[name]
        if cur.nil?
          @sqls.concat(@d.create_table(t))
          t.indexes.each { |i| @sqls.concat(@d.create_index(i)) }
        else
          alter_table(cur, t)
        end
      end

      dropped.each { |n| @sqls.concat(@d.drop_table(n)) }

      @to.foreign_keys.each do |fk|
        other = find_fk(@from, fk)
        next if !other.nil? && other.same?(fk)

        @sqls.concat(@d.add_foreign_key(fk))
      end

      @sqls
    end

    private

    def find_fk(schema, fk)
      schema.foreign_keys.find { |f| f.from_table == fk.from_table && f.name == fk.name }
    end

    def alter_table(cur, t)
      pk_changed = cur.primary_key != t.primary_key ||
                   t.primary_key.any? { |c| !same_pk_column?(cur.column(c), t.column(c)) }
      Munagi.warn("primary key of `#{t.name}` differs, but munagi does not change primary keys") if pk_changed

      opt = @d.table_options_differ(cur, t)
      Munagi.warn("table option `#{opt}` of `#{t.name}` differs, but munagi does not change table options") unless opt.nil?

      added = []
      cur.constraints.each do |c|
        other = t.constraint(c.name)
        sqls = other.nil? ? nil : @d.change_constraint(t, c, other)
        if sqls.nil?
          @sqls.concat(@d.drop_constraint(t, c))
          added << other unless other.nil?
        else
          @sqls.concat(sqls)
        end
      end
      t.constraints.each { |c| added << c if cur.constraint(c.name).nil? }

      cur.indexes.each do |i|
        other = t.index(i.name)
        next if other.nil? && @d.implicit_index?(i, @to)

        @sqls.concat(@d.drop_index(i)) if other.nil? || !other.same?(i)
      end

      t.columns.each do |c|
        next if pk_changed && (t.primary_key.include?(c.name) || cur.primary_key.include?(c.name))

        old = cur.column(c.name)
        if old.nil?
          @sqls.concat(@d.add_column(t, c))
        elsif !@d.same_column?(old, c)
          @sqls.concat(@d.alter_column(t, old, c))
        end
      end

      cur.columns.each do |c|
        next if pk_changed && cur.primary_key.include?(c.name)

        @sqls.concat(@d.drop_column(t, c)) if t.column(c.name).nil?
      end

      t.indexes.each do |i|
        other = cur.index(i.name)
        @sqls.concat(@d.create_index(i)) if other.nil? || !other.same?(i)
      end

      added.each { |c| @sqls.concat(@d.add_constraint(t, c)) }

      @sqls.concat(@d.table_comment(t)) if cur.comment != t.comment
    end

    def same_pk_column?(a, b)
      return false if a.nil? || b.nil?

      @d.same_type?(a, b) && @d.same_default?(a, b)
    end
  end
end
