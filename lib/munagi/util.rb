module Munagi
  module Util
    def self.quote_ident(name)
      "\"" + name.gsub("\"", "\"\"") + "\""
    end

    def self.quote_literal(s)
      "'" + s.gsub("'", "''") + "'"
    end

    def self.array_element(s)
      return s if s.match?(/\A[^\s{},"\\]+\z/) && s.downcase != "null"

      "\"" + s.gsub("\\", "\\\\\\\\").gsub("\"", "\\\\\"") + "\""
    end

    def self.unquote_ident(s)
      s = s.strip
      return s[1..-2].gsub("\"\"", "\"") if s.length >= 2 && s.start_with?("\"") && s.end_with?("\"")

      s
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
          return false if depth < 0
        end
      end
      depth == 0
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
        elsif c == "'" || c == "\""
          quote = c
          cur << c
        elsif c == "("
          depth += 1
          cur << c
        elsif c == ")"
          depth -= 1
          cur << c
        elsif c == "," && depth == 0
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
      return false if name == "schema_migrations" || name == "ar_internal_metadata"
      return false if !only.empty? && !only.include?(name)

      ignore.none? { |re| Regexp.new(re).match?(name) }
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
