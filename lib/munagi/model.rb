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

  class Column
    attr_accessor :name, :sql_type, :array, :null, :default, :comment, :collation, :enum_type

    def initialize(name, sql_type)
      @name = name
      @sql_type = sql_type
      @enum_type = nil
      @array = false
      @null = true
      @default = nil
      @comment = nil
      @collation = nil
    end

    def full_type
      @array ? "#{@sql_type}[]" : @sql_type
    end

    def serial?
      d = @default
      !d.nil? && d.serial?
    end
  end

  class Index
    attr_accessor :name, :table, :columns, :expression, :unique, :access_method, :where, :orders, :lengths, :index_type

    def initialize(name, table)
      @name = name
      @table = table
      @columns = []
      @expression = nil
      @unique = false
      @access_method = "btree"
      @where = nil
      @orders = {}
      @lengths = {}
      @index_type = nil
    end

    def same?(other)
      @columns == other.columns &&
        Util.squish_parens(@expression) == Util.squish_parens(other.expression) &&
        @unique == other.unique &&
        @access_method == other.access_method &&
        Util.squish_parens(@where) == Util.squish_parens(other.where) &&
        @orders == other.orders &&
        @lengths == other.lengths &&
        @index_type == other.index_type
    end
  end

  class ForeignKey
    attr_accessor :name, :from_table, :to_table, :columns, :primary_key, :on_delete, :on_update

    def initialize(name, from_table, to_table)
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
    attr_accessor :kind, :name, :table, :expression, :columns, :validate, :deferrable, :using, :where,
                  :nulls_not_distinct

    def initialize(kind, name, table)
      @kind = kind
      @name = name
      @table = table
      @expression = ""
      @columns = []
      @validate = true
      @deferrable = nil
      @using = nil
      @where = nil
      @nulls_not_distinct = false
    end
  end

  class Table
    attr_accessor :name, :columns, :primary_key, :indexes, :comment, :charset, :collation, :engine, :constraints

    def initialize(name)
      @name = name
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

  class Schema
    attr_accessor :tables, :foreign_keys, :extensions, :executes, :enums

    def initialize
      @tables = {}
      @enums = {}
      @foreign_keys = []
      @extensions = []
      @executes = []
    end

    def table_names
      @tables.keys.sort
    end

    def filter!(only, ignore)
      @tables.each_key do |name|
        next if Util.target?(name, only, ignore)

        @tables.delete(name)
      end
      @foreign_keys = @foreign_keys.select { |fk| Util.target?(fk.from_table, only, ignore) }
    end
  end
end
