module Munagi
  # A column default. kind is str, int, float, bool, expr, array or serial
  # (an auto-generated key: a sequence, an identity or AUTO_INCREMENT).
  class Value
    attr_reader :kind, :text, :items

    def initialize(kind, text, items = [])
      @kind = kind
      @text = text
      @items = items
    end

    def serial?
      @kind == "serial"
    end

    def numeric?
      return true if @kind == "int" || @kind == "float"

      @kind == "str" && @text.match?(/\A-?\d+(\.\d+)?\z/)
    end

    def same?(other, numeric_column)
      return @text.to_f == other.text.to_f if numeric_column && numeric? && other.numeric? # rubocop:disable Lint/FloatComparison -- both are parsed from the same literal forms
      return false if @kind != other.kind
      return @items == other.items if @kind == "array"
      return Util.squish_parens(@text).downcase == Util.squish_parens(other.text).downcase if @kind == "expr"

      @text == other.text
    end

    def to_ruby
      case @kind
      when "str" then @text.inspect
      when "expr" then "-> { #{@text.inspect} }"
      when "array" then "[" + @items.map(&:inspect).join(", ") + "]"
      else @text
      end
    end
  end

  # generated is the expression of a generated column (t.virtual), which
  # is stored when `stored`.
  class Column
    attr_accessor :source, :name, :sql_type, :array, :null, :default, :comment, :collation, :enum_type, :renamed_from, :generated,
                  :stored

    def initialize(name, sql_type)
      @source = nil
      @name = name
      @sql_type = sql_type
      @enum_type = nil
      @renamed_from = nil
      @array = false
      @null = true
      @default = nil
      @comment = nil
      @collation = nil
      @generated = nil
      @stored = false
    end

    def full_type
      @array ? "#{@sql_type}[]" : @sql_type
    end

    def serial?
      d = @default
      !d.nil? && d.serial?
    end
  end

  # opclasses gives a column's operator class, where it is not the default.
  class Index
    attr_accessor :source, :name, :table, :columns, :expression, :unique, :access_method, :where, :orders, :lengths, :index_type,
                  :opclasses

    def initialize(name, table)
      @source = nil
      @name = name
      @table = table
      @columns = []
      @expression = nil
      @unique = false
      @access_method = "btree"
      @where = nil
      @orders = {}
      @lengths = {}
      @opclasses = {}
      @index_type = nil
    end

    def same?(other)
      Util.squish_parens(@expression) == Util.squish_parens(other.expression) && same_besides_expression?(other)
    end

    def same_besides_expression?(other)
      @columns == other.columns &&
        @unique == other.unique &&
        @access_method == other.access_method &&
        Util.squish_parens(@where) == Util.squish_parens(other.where) &&
        @orders == other.orders &&
        @lengths == other.lengths &&
        @opclasses == other.opclasses &&
        @index_type == other.index_type
    end
  end

  class ForeignKey
    attr_accessor :source, :name, :from_table, :to_table, :columns, :primary_key, :on_delete, :on_update

    def initialize(name, from_table, to_table)
      @source = nil
      @name = name
      @from_table = from_table
      @to_table = to_table
      @columns = []
      @primary_key = []
      @on_delete = nil
      @on_update = nil
    end

    def same?(other)
      @from_table == other.from_table && @to_table == other.to_table &&
        @columns == other.columns && @primary_key == other.primary_key &&
        @on_delete == other.on_delete && @on_update == other.on_update
    end
  end

  # A table constraint. kind is check, unique or exclusion. A check or
  # exclusion constraint has an expression; a unique one has columns.
  class Constraint
    attr_accessor :source, :kind, :name, :table, :expression, :columns, :validate, :deferrable, :access_method, :where,
                  :nulls_not_distinct

    def initialize(kind, name, table)
      @source = nil
      @kind = kind
      @name = name
      @table = table
      @expression = ""
      @columns = []
      @validate = true
      @deferrable = nil
      @access_method = nil
      @where = nil
      @nulls_not_distinct = false
    end
  end

  class Table
    attr_accessor :source, :name, :columns, :primary_key, :indexes, :comment, :charset, :collation, :engine, :constraints,
                  :renamed_from, :primary_key_name, :partition_by

    def initialize(name)
      @source = nil
      @name = name
      @renamed_from = nil
      @primary_key_name = nil
      @partition_by = nil
      @columns = []
      @primary_key = []
      @indexes = []
      @constraints = []
      @comment = nil
      @charset = nil
      @collation = nil
      @engine = nil
    end

    def column(name)
      @columns.find { |c| c.name == name }
    end

    def index(name)
      @indexes.find { |i| i.name == name }
    end

    def constraint(name)
      @constraints.find { |c| c.name == name }
    end
  end

  # A PostgreSQL partition: CREATE TABLE name PARTITION OF parent bound.
  # bound is what follows FOR VALUES, or DEFAULT.
  class Partition
    attr_accessor :source, :name, :parent, :bound, :partition_by

    def initialize(name, parent, bound)
      @source = nil
      @name = name
      @parent = parent
      @bound = bound
      @partition_by = nil
    end
  end

  # indexes are those of a materialized view.
  class View
    attr_accessor :source, :name, :definition, :materialized, :indexes

    def initialize(name, definition, materialized)
      @source = nil
      @name = name
      @definition = definition
      @materialized = materialized
      @indexes = []
    end

    def index(name)
      @indexes.find { |i| i.name == name }
    end

    # Whether the query names `name`, a guess at whether it uses it.
    def mentions?(name)
      @definition.match?(/\b#{Regexp.escape(name)}\b/)
    end

    # Databases store a view's query in their own layout, so only spacing
    # and case are ignored.
    def same?(other)
      @materialized == other.materialized && Util.squish(@definition).downcase == Util.squish(other.definition).downcase
    end
  end

  # A model object's source is where the Schemafile gives it, as
  # "path:line"; nil for one read from the database. execute_sources are
  # those of executes.
  class Schema
    attr_accessor :tables, :foreign_keys, :extensions, :executes, :enums, :views, :partitions, :execute_sources

    def initialize
      @tables = {}
      @partitions = {}
      @enums = {}
      @views = {}
      @foreign_keys = []
      @extensions = []
      @executes = []
      @execute_sources = []
    end

    def table_names
      @tables.keys.sort
    end

    # Rename a table and every reference to it.
    def rename_table(old, new)
      t = @tables.delete(old)
      t.name = new
      @tables[new] = t
      t.indexes.each { |i| i.table = new }
      t.constraints.each { |c| c.table = new }
      @foreign_keys.each do |fk|
        fk.from_table = new if fk.from_table == old
        fk.to_table = new if fk.to_table == old
      end
      @partitions.each_value { |p| p.parent = new if p.parent == old }
    end

    # Rename a column and every reference to it by name.
    def rename_column(table, old, new)
      t = @tables[table]
      t.column(old).name = new
      t.primary_key = t.primary_key.map { |c| c == old ? new : c }
      t.indexes.each do |i|
        i.columns = i.columns.map { |c| c == old ? new : c }
        i.orders[new] = i.orders.delete(old) if i.orders.key?(old)
        i.lengths[new] = i.lengths.delete(old) if i.lengths.key?(old)
        i.opclasses[new] = i.opclasses.delete(old) if i.opclasses.key?(old)
      end
      t.constraints.each { |c| c.columns = c.columns.map { |x| x == old ? new : x } }
      @foreign_keys.each do |fk|
        fk.columns = fk.columns.map { |c| c == old ? new : c } if fk.from_table == table
        fk.primary_key = fk.primary_key.map { |c| c == old ? new : c } if fk.to_table == table
      end
    end

    # Collect the names first: deleting from a hash while iterating it
    # skips the next key.
    def filter!(only, ignore)
      @tables.keys.reject { |name| Util.target?(name, only, ignore) }.each { |name| @tables.delete(name) }
      @foreign_keys = @foreign_keys.select { |fk| Util.target?(fk.from_table, only, ignore) }
      @views.keys.reject { |name| Util.target?(name, only, ignore) }.each { |name| @views.delete(name) }
      @partitions.keys.reject { |name| Util.target?(name, only, ignore) }.each { |name| @partitions.delete(name) }
    end
  end
end
