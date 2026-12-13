module Munagi
  module Util
    def self.unquote_ident(s)
      s = s.strip
      return s[1..-2].gsub("\"\"", "\"") if s.length >= 2 && s.start_with?("\"") && s.end_with?("\"")

      s
    end

    # A hash key as written in Ruby: title: or "odd key":
    def self.symbol_key(k)
      k.match?(/\A[a-z_]\w*\z/) ? k : k.inspect
    end

    def self.squish(s)
      s.strip.gsub(/\s+/, " ")
    end

    # Normalize an SQL expression for comparison: PostgreSQL wraps WHERE
    # clauses and expressions in parentheses that the Schemafile may omit.
    def self.squish_parens(s)
      return "" if s.nil?

      t = squish(s)
      t = t[1..-2].strip while t.start_with?("(") && t.end_with?(")") && balanced?(t[1..-2])
      t
    end

    def self.balanced?(s)
      depth = 0
      s.each_char do |c|
        if c == "("
          depth += 1
        elsif c == ")"
          depth -= 1
          return false if depth.negative?
        end
      end
      depth.zero?
    end

    # Split on commas outside parentheses and quotes.
    def self.split_top(s)
      parts = []
      depth = 0
      quote = ""
      cur = +""
      s.each_char do |c|
        if quote != ""
          quote = "" if c == quote
          cur << c
        elsif ["'", "\""].include?(c)
          quote = c
          cur << c
        elsif c == "("
          depth += 1
          cur << c
        elsif c == ")"
          depth -= 1
          cur << c
        elsif c == "," && depth.zero?
          parts << cur.strip
          cur = +""
        else
          cur << c
        end
      end
      parts << cur.strip unless cur.strip.empty?
      parts
    end

    def self.target?(name, only, ignore)
      return false if %w[schema_migrations ar_internal_metadata].include?(name)
      return false if !only.empty? && !only.include?(name)

      ignore.none? { |re| ignore_regexp(re).match?(name) }
    end

    def self.ignore_regexp(re)
      Regexp.new(re)
    rescue RegexpError => e
      raise Error, "--ignore-tables: invalid regexp `#{re}`: #{e.message}"
    end

    # A statement without surrounding space and trailing semicolons.
    def self.strip_sql(s)
      s.strip.sub(/;+\z/, "").strip
    end

    # Rails' default names: chk_rails_..., uniq_rails_..., excl_rails_...
    def self.default_constraint_name(prefix, identifier)
      "#{prefix}_rails_" + Digest::SHA256.hexdigest(identifier)[0, 10]
    end

    def self.default_fk_name(table, column)
      "fk_rails_" + Digest::SHA256.hexdigest("#{table}_#{column}_fk")[0, 10]
    end

    def self.singularize(word)
      return word[0..-4] + "y" if word.end_with?("ies")
      return word[0..-3] if word.end_with?("ses") || word.end_with?("xes") || word.end_with?("ches") || word.end_with?("shes")
      return word[0..-2] if word.end_with?("s") && !word.end_with?("ss")

      word
    end

    def self.pluralize(word)
      return word[0..-2] + "ies" if word.match?(/[^aeiou]y\z/)
      return word + "es" if word.match?(/(s|x|z|ch|sh)\z/)

      word + "s"
    end
  end
end
