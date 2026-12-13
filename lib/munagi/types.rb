module Munagi
  # How a column type is written in the Schemafile: `t.<type> "name", <opts>`.
  class DumpType
    attr_reader :type, :opts, :raw

    def initialize(type, opts, raw = nil)
      @type = type
      @opts = opts
      @raw = raw
    end
  end

  # Conversion between Rails column types and PostgreSQL types. Types are
  # kept in the form format_type() prints, such as "character varying(255)".
  module Types
    SAME_NAME = %w[
      boolean date text bigint money json jsonb uuid inet cidr macaddr macaddr8 citext hstore ltree xml
      tsvector tsquery point line lseg box path polygon circle interval daterange int4range int8range
      numrange tsrange tstzrange oid
    ].freeze

    ALIASES = {
      "varchar" => "character varying",
      "char" => "character",
      "int" => "integer",
      "int4" => "integer",
      "int8" => "bigint",
      "int2" => "smallint",
      "bool" => "boolean",
      "float8" => "double precision",
      "float4" => "real",
      "decimal" => "numeric",
      "timestamp" => "timestamp without time zone",
      "timestamptz" => "timestamp with time zone",
      "time" => "time without time zone",
      "timetz" => "time with time zone",
      "varbit" => "bit varying",
    }.freeze

    # Rails column type and options -> PostgreSQL type.
    # precision is -1 when the option is absent, nil when it is `precision: nil`.
    def self.to_sql(type, limit, precision, scale)
      case type
      when "string"
        limit ? "character varying(#{limit})" : "character varying"
      when "integer"
        return "smallint" if limit && limit <= 2
        return "bigint" if limit && limit > 4

        "integer"
      when "float"
        limit && limit <= 24 ? "real" : "double precision"
      when "decimal", "numeric"
        return "numeric" if precision.nil? || precision < 0

        "numeric(#{precision},#{scale || 0})"
      when "datetime", "timestamp"
        timestamp("timestamp", "without", precision, 6)
      when "timestamptz"
        timestamp("timestamp", "with", precision, 6)
      when "time"
        timestamp("time", "without", precision, -1)
      when "binary"
        "bytea"
      when "bit"
        "bit(#{limit || 1})"
      when "bit_varying"
        limit ? "bit varying(#{limit})" : "bit varying"
      else
        return type if SAME_NAME.include?(type)

        raise Error, "unknown column type: #{type}"
      end
    end

    def self.timestamp(base, zone, precision, default)
      p = precision.nil? ? -1 : (precision < 0 ? default : precision)
      p < 0 ? "#{base} #{zone} time zone" : "#{base}(#{p}) #{zone} time zone"
    end

    # A type written with t.column "name", "<sql>": normalize its spelling.
    def self.canonical(sql)
      s = Util.squish(sql.downcase)
      m = s.match(/\A([a-z0-9 ]+?)\s*(\(.*\))?\z/)
      return s if m.nil?

      base = m[1]
      args = (m[2] || "").gsub(" ", "")
      base = ALIASES[base] || base
      if (z = base.match(/\A(timestamp|time) (with|without) time zone\z/))
        return "#{z[1]}#{args} #{z[2]} time zone"
      end
      return "numeric(#{args[1..-2]},0)" if base == "numeric" && !args.empty? && !args.include?(",")

      base + args
    end

    def self.numeric?(sql)
      s = canonical(sql)
      %w[smallint integer bigint real double\ precision].include?(s) || s.start_with?("numeric")
    end

    # PostgreSQL type -> how it is written in the Schemafile.
    def self.from_sql(sql)
      s = canonical(sql)
      return DumpType.new("integer", ["limit: 2"]) if s == "smallint"
      return DumpType.new("integer", []) if s == "integer"
      return DumpType.new("float", ["limit: 24"]) if s == "real"
      return DumpType.new("float", []) if s == "double precision"
      return DumpType.new("binary", []) if s == "bytea"
      return DumpType.new("string", []) if s == "character varying"
      return DumpType.new("decimal", []) if s == "numeric"
      return DumpType.new("bit_varying", []) if s == "bit varying"
      return DumpType.new(s, []) if SAME_NAME.include?(s)

      if (m = s.match(/\Acharacter varying\((\d+)\)\z/))
        return DumpType.new("string", ["limit: #{m[1]}"])
      end
      if (m = s.match(/\Anumeric\((\d+),(\d+)\)\z/))
        opts = ["precision: #{m[1]}"]
        opts << "scale: #{m[2]}" if m[2] != "0"
        return DumpType.new("decimal", opts)
      end
      if (m = s.match(/\Abit\((\d+)\)\z/))
        return DumpType.new("bit", ["limit: #{m[1]}"])
      end
      if (m = s.match(/\Abit varying\((\d+)\)\z/))
        return DumpType.new("bit_varying", ["limit: #{m[1]}"])
      end
      if (m = s.match(/\A(timestamp|time)(\((\d+)\))? (with|without) time zone\z/))
        type = m[1] == "time" ? "time" : (m[4] == "with" ? "timestamptz" : "datetime")
        return DumpType.new("time", m[3] ? ["precision: #{m[3]}"] : []) if type == "time" && m[4] == "without"

        if type != "time"
          return DumpType.new(type, []) if m[3] == "6"
          return DumpType.new(type, m[3] ? ["precision: #{m[3]}"] : ["precision: nil"])
        end
      end

      DumpType.new("column", [], sql)
    end
  end
end
