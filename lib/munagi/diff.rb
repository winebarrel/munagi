module Munagi
  # Compute the SQL statements that turn `from` (usually the database)
  # into `to` (usually the Schemafile).
  class Diff
    ACTION_SQL = { "cascade" => "CASCADE", "nullify" => "SET NULL", "restrict" => "RESTRICT" }.freeze

    def initialize(from, to, drop_table)
      @from = from
      @to = to
      @drop_table = drop_table
      @sqls = []
    end

    def self.statements(from, to, drop_table)
      new(from, to, drop_table).statements
    end

    def statements
      (@to.extensions - @from.extensions).each do |e|
        @sqls << "CREATE EXTENSION IF NOT EXISTS #{q(e)}"
      end

      dropped = @drop_table ? @from.table_names.reject { |n| @to.tables.key?(n) } : []

      @from.foreign_keys.each do |fk|
        next unless @to.tables.key?(fk.from_table) || dropped.include?(fk.from_table)

        other = find_fk(@to, fk)
        next if !other.nil? && other.same?(fk)

        @sqls << "ALTER TABLE #{q(fk.from_table)} DROP CONSTRAINT #{q(fk.name)}"
      end

      @to.table_names.each do |name|
        t = @to.tables[name]
        cur = @from.tables[name]
        if cur.nil?
          create_table(t)
        else
          alter_table(cur, t)
        end
      end

      dropped.each { |n| @sqls << "DROP TABLE #{q(n)}" }

      @to.foreign_keys.each do |fk|
        other = find_fk(@from, fk)
        next if !other.nil? && other.same?(fk)

        @sqls << add_foreign_key(fk)
      end

      @sqls
    end

    private

    def q(name)
      Util.quote_ident(name)
    end

    def find_fk(schema, fk)
      schema.foreign_keys.find { |f| f.from_table == fk.from_table && f.name == fk.name }
    end

    def column_type(c)
      if c.serial? && !c.array
        case Types.canonical(c.sql_type)
        when "smallint" then return "smallserial"
        when "integer" then return "serial"
        when "bigint" then return "bigserial"
        end
      end
      c.full_type
    end

    def column_def(c)
      s = "#{q(c.name)} #{column_type(c)}"
      d = c.default
      s += " DEFAULT #{d.to_sql}" if !d.nil? && !d.serial?
      s += " NOT NULL" unless c.null
      s
    end

    def create_table(t)
      defs = t.columns.map { |c| "  " + column_def(c) }
      defs << "  PRIMARY KEY (" + t.primary_key.map { |c| q(c) }.join(", ") + ")" unless t.primary_key.empty?
      @sqls << "CREATE TABLE #{q(t.name)} (\n" + defs.join(",\n") + "\n)"
      @sqls << "COMMENT ON TABLE #{q(t.name)} IS #{Util.quote_literal(t.comment)}" unless t.comment.nil?
      t.columns.each do |c|
        @sqls << comment_column(t.name, c.name, c.comment) unless c.comment.nil?
      end
      t.indexes.each { |i| @sqls << create_index(i) }
    end

    def comment_column(table, column, comment)
      "COMMENT ON COLUMN #{q(table)}.#{q(column)} IS #{comment.nil? ? 'NULL' : Util.quote_literal(comment)}"
    end

    def alter_table(cur, t)
      table = q(t.name)
      pk_changed = cur.primary_key != t.primary_key ||
                   t.primary_key.any? { |c| !same_column?(cur.column(c), t.column(c)) }
      Munagi.warn("primary key of `#{t.name}` differs, but munagi does not change primary keys") if pk_changed

      cur.indexes.each do |i|
        other = t.index(i.name)
        @sqls << "DROP INDEX #{q(i.name)}" if other.nil? || !other.same?(i)
      end

      t.columns.each do |c|
        next if pk_changed && (t.primary_key.include?(c.name) || cur.primary_key.include?(c.name))

        old = cur.column(c.name)
        if old.nil?
          @sqls << "ALTER TABLE #{table} ADD COLUMN #{column_def(c)}"
        else
          alter_column(t.name, old, c)
        end
      end

      cur.columns.each do |c|
        next if pk_changed && cur.primary_key.include?(c.name)

        @sqls << "ALTER TABLE #{table} DROP COLUMN #{q(c.name)}" if t.column(c.name).nil?
      end

      t.indexes.each do |i|
        other = cur.index(i.name)
        @sqls << create_index(i) if other.nil? || !other.same?(i)
      end

      if cur.comment != t.comment
        @sqls << "COMMENT ON TABLE #{table} IS #{t.comment.nil? ? 'NULL' : Util.quote_literal(t.comment)}"
      end
    end

    def same_column?(a, b)
      return false if a.nil? || b.nil?

      a.same_type?(b) && a.same_default?(b)
    end

    def alter_column(table_name, old, c)
      table = q(table_name)
      col = q(c.name)
      @sqls << "ALTER TABLE #{table} ALTER COLUMN #{col} TYPE #{c.full_type}" unless old.same_type?(c)

      unless old.same_default?(c)
        d = c.default
        if old.serial? || (!d.nil? && d.serial?)
          Munagi.warn("default of `#{table_name}.#{c.name}` differs, but munagi does not change serial columns")
        elsif d.nil?
          @sqls << "ALTER TABLE #{table} ALTER COLUMN #{col} DROP DEFAULT"
        else
          @sqls << "ALTER TABLE #{table} ALTER COLUMN #{col} SET DEFAULT #{d.to_sql}"
        end
      end

      if old.null != c.null
        @sqls << "ALTER TABLE #{table} ALTER COLUMN #{col} #{c.null ? 'DROP' : 'SET'} NOT NULL"
      end

      @sqls << comment_column(table_name, c.name, c.comment) if old.comment != c.comment
    end

    def create_index(i)
      cols = if i.expression.nil?
               i.columns.map { |c| i.orders[c] == "desc" ? "#{q(c)} DESC" : q(c) }.join(", ")
             else
               i.expression
             end
      s = "CREATE #{i.unique ? 'UNIQUE ' : ''}INDEX #{q(i.name)} ON #{q(i.table)} USING #{i.access_method} (#{cols})"
      s += " WHERE #{i.where}" unless i.where.nil?
      s
    end

    def add_foreign_key(fk)
      s = "ALTER TABLE #{q(fk.from_table)} ADD CONSTRAINT #{q(fk.name)} FOREIGN KEY (" +
          fk.columns.map { |c| q(c) }.join(", ") + ") REFERENCES #{q(fk.to_table)} (" +
          fk.primary_key.map { |c| q(c) }.join(", ") + ")"
      s += " ON DELETE #{ACTION_SQL[fk.on_delete]}" unless fk.on_delete.nil?
      s += " ON UPDATE #{ACTION_SQL[fk.on_update]}" unless fk.on_update.nil?
      s
    end
  end
end
