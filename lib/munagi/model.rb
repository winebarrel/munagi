module Munagi
  # A column default. kind is str, int, float, bool, expr, array or serial
  # (a sequence-backed default such as nextval(...) or an identity column).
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
      return @text.to_f == other.text.to_f if numeric_column && numeric? && other.numeric?
      return false if @kind != other.kind
      return @items == other.items if @kind == "array"
      return Util.squish(@text) == Util.squish(other.text) if @kind == "expr"

      @text == other.text
    end

    def to_sql
      case @kind
      when "str" then Util.quote_literal(@text)
      when "array"
        Util.quote_literal("{" + @items.map { |i| Util.array_element(i) }.join(",") + "}")
      else @text
      end
    end

    def to_ruby
      case @kind
      when "str" then @text.inspect
      when "expr" then "-> { #{@text.inspect} }"
      when "array" then "[" + @items.map { |i| i.inspect }.join(", ") + "]"
      else @text
      end
    end
  end

  class Column
    attr_accessor :name, :sql_type, :array, :null, :default, :comment

    def initialize(name, sql_type)
      @name = name
      @sql_type = sql_type
      @array = false
      @null = true
      @default = nil
      @comment = nil
    end

    def full_type
      @array ? "#{@sql_type}[]" : @sql_type
    end

    def serial?
      d = @default
      !d.nil? && d.serial?
    end

    def same_type?(other)
      @array == other.array && Types.canonical(@sql_type) == Types.canonical(other.sql_type)
    end

    def same_default?(other)
      a = @default
      b = other.default
      return b.nil? if a.nil?
      return false if b.nil?

      a.same?(b, Types.numeric?(@sql_type) && !@array)
    end
  end

  class Index
    attr_accessor :name, :table, :columns, :expression, :unique, :access_method, :where, :orders

    def initialize(name, table)
      @name = name
      @table = table
      @columns = []
      @expression = nil
      @unique = false
      @access_method = "btree"
      @where = nil
      @orders = {}
    end

    def same?(other)
      @columns == other.columns &&
        Util.squish_parens(@expression) == Util.squish_parens(other.expression) &&
        @unique == other.unique &&
        @access_method == other.access_method &&
        Util.squish_parens(@where) == Util.squish_parens(other.where) &&
        @orders == other.orders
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

  class Table
    attr_accessor :name, :columns, :primary_key, :indexes, :comment

    def initialize(name)
      @name = name
      @columns = []
      @primary_key = []
      @indexes = []
      @comment = nil
    end

    def column(name)
      @columns.find { |c| c.name == name }
    end

    def index(name)
      @indexes.find { |i| i.name == name }
    end
  end

  class Schema
    attr_accessor :tables, :foreign_keys, :extensions, :executes

    def initialize
      @tables = {}
      @foreign_keys = []
      @extensions = []
      @executes = []
    end

    def table_names
      @tables.keys.sort
    end

    def filter!(only, ignore)
      @tables.keys.each do |name|
        next if Util.target?(name, only, ignore)

        @tables.delete(name)
      end
      @foreign_keys = @foreign_keys.select { |fk| Util.target?(fk.from_table, only, ignore) }
    end
  end
end
