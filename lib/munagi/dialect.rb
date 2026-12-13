module Munagi
  # A Rails column type with its options, as written in the Schemafile.
  # precision is -1 when the option is absent and nil for `precision: nil`.
  class TypeSpec
    attr_accessor :type, :limit, :precision, :scale, :unsigned, :size

    def initialize(type)
      @type = type
      @limit = nil
      @precision = -1
      @scale = nil
      @unsigned = false
      @size = nil
    end
  end

  # How a column type is written in the Schemafile: `t.<type> "name", <opts>`.
  # opts come before `default:`, suffix after `comment:`.
  class DumpType
    attr_reader :type, :opts, :raw, :suffix

    def initialize(type, opts, raw = nil, suffix = [])
      @type = type
      @opts = opts
      @raw = raw
      @suffix = suffix
    end
  end

  # What differs between databases: types, reading the schema, DDL and the
  # details of the Schemafile.
  class Dialect
    COMMON_TYPES = %w[
      string text integer bigint float decimal numeric boolean date datetime timestamp time binary json
    ].freeze

    # --allow-pk-change
    attr_accessor :allow_pk_change

    def name
      ""
    end

    def column_types
      COMMON_TYPES
    end

    def to_sql(spec)
      raise Error, "unknown column type: #{spec.type}"
    end

    def canonical(sql)
      Util.squish(sql.downcase)
    end

    def numeric?(_sql)
      false
    end

    def from_sql(sql)
      DumpType.new("column", [], sql)
    end

    def quote(name)
      name
    end

    def literal(s)
      "'" + s.gsub("'", "''") + "'"
    end

    def transactional?
      false
    end

    def introspect(_db)
      Schema.new
    end

    def default_pk_type
      "bigint"
    end

    def pk_default(_type)
      nil
    end

    def same_type?(a, b)
      a.array == b.array && canonical(a.sql_type) == canonical(b.sql_type)
    end

    def same_default?(a, b)
      x = a.default
      y = b.default
      return y.nil? if x.nil?
      return false if y.nil?

      x.same?(y, numeric?(a.sql_type) && !a.array)
    end

    # Attributes besides type, default, null and comment. `desired` is the
    # Schemafile side.
    def same_extra?(_current, _desired)
      true
    end

    def same_column?(a, b)
      same_type?(a, b) && same_default?(a, b) && a.null == b.null && a.comment == b.comment && same_extra?(a, b) &&
        same_generated?(a, b)
    end

    # The database rewrites the expression of a generated column, so only
    # outer parentheses, spacing and case are ignored.
    def same_generated?(a, b)
      return a.generated.nil? && b.generated.nil? if a.generated.nil? || b.generated.nil?

      a.stored == b.stored && Util.squish_parens(a.generated).downcase == Util.squish_parens(b.generated).downcase
    end

    def value_sql(v)
      case v.kind
      when "str" then literal(v.text)
      when "bool" then v.text.upcase
      else v.text
      end
    end

    # DDL. Each returns a list of statements.

    def create_extension(_name)
      Munagi.warn("enable_extension is ignored on #{name}")
      []
    end

    def create_table(_t)
      []
    end

    def drop_table(name)
      ["DROP TABLE #{quote(name)}"]
    end

    # Change the primary key of `current` to that of `desired`. sqls are the
    # changes to the columns of the old and new keys.
    def change_primary_key(_current, _desired, sqls)
      sqls
    end

    def rename_table(old, new)
      ["ALTER TABLE #{quote(old)} RENAME TO #{quote(new)}"]
    end

    def rename_column(table, old, new)
      ["ALTER TABLE #{quote(table)} RENAME COLUMN #{quote(old)} TO #{quote(new)}"]
    end

    def add_column(_t, _c)
      []
    end

    def drop_column(t, c)
      ["ALTER TABLE #{quote(t.name)} DROP COLUMN #{quote(c.name)}"]
    end

    def alter_column(_t, _current, _desired)
      []
    end

    def create_index(_i)
      []
    end

    def drop_index(_i)
      []
    end

    def table_comment(_t)
      []
    end

    def table_options_differ(_current, _desired)
      nil
    end

    def drop_foreign_key(_fk)
      []
    end

    def add_foreign_key(fk)
      action = { "cascade" => "CASCADE", "nullify" => "SET NULL", "restrict" => "RESTRICT" }
      s = "ALTER TABLE #{quote(fk.from_table)} ADD CONSTRAINT #{quote(fk.name)} FOREIGN KEY (" +
          fk.columns.map { |c| quote(c) }.join(", ") + ") REFERENCES #{quote(fk.to_table)} (" +
          fk.primary_key.map { |c| quote(c) }.join(", ") + ")"
      s += " ON DELETE #{action[fk.on_delete]}" unless fk.on_delete.nil?
      s += " ON UPDATE #{action[fk.on_update]}" unless fk.on_update.nil?
      [s]
    end

    # Enum types (create_enum), PostgreSQL only.
    def enum_type_sql(_name)
      raise Error, "enum types are not supported on #{name}; use t.column \"name\", \"enum(...)\""
    end

    # Partitioning. partition_by is the clause after PARTITION BY.
    def same_partitioning?(a, b)
      Util.squish(a || "").downcase == Util.squish(b || "").downcase
    end

    def create_partition(_p)
      raise Error, "create_partition is not supported on #{name}; give the partitions in options: \"PARTITION BY ...\""
    end

    # Views. A view that changes is dropped and created again.
    def create_view(v)
      raise Error, "materialized views are not supported on #{name}" if v.materialized

      ["CREATE VIEW #{quote(v.name)} AS\n#{v.definition}"]
    end

    def supports_materialized_view?
      false
    end

    # Put the views and expressions of the Schemafile `dsl` that look
    # changed from those of the database `current` in the database's layout,
    # where they are the same.
    def normalize(_db, _current, _dsl); end

    def drop_view(v)
      ["DROP #{"MATERIALIZED " if v.materialized}VIEW #{quote(v.name)}"]
    end

    # check, unique or exclusion
    def supports_constraint?(kind)
      kind == "check"
    end

    # Constraints. The definition goes in CREATE TABLE and ADD CONSTRAINT.
    def constraint_def(c)
      "CONSTRAINT #{quote(c.name)} CHECK (#{c.expression})"
    end

    def add_constraint(t, c)
      ["ALTER TABLE #{quote(t.name)} ADD #{constraint_def(c)}"]
    end

    def drop_constraint(t, c)
      ["ALTER TABLE #{quote(t.name)} DROP CONSTRAINT #{quote(c.name)}"]
    end

    # Statements that make the current constraint match the desired one
    # without recreating it, or nil when it has to be recreated.
    def change_constraint(_t, current, desired)
      same_expression?(current.expression, desired.expression) ? [] : nil
    end

    def same_expression?(a, b)
      Util.squish_parens(a).downcase == Util.squish_parens(b).downcase
    end

    # `current` from the database, `desired` from the Schemafile.
    def same_index?(current, desired)
      current.same?(desired)
    end

    # An index the database keeps for its own reasons, which the Schemafile
    # need not declare.
    def implicit_index?(_index, _schema)
      false
    end

    # Schemafile output.

    def table_options(_t)
      []
    end

    def column_options(_c, _t)
      []
    end

    def index_options(_i)
      []
    end

    # The opclass option of an index.
    def supports_opclass?
      false
    end

    def supports_array_default?
      false
    end

    # The create_table option for an auto-generated integer key.
    def serial_integer_id
      "id: :integer"
    end
  end
end
