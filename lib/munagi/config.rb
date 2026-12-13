module Munagi
  # Turn the -c argument into a libpq connection string. It may be a
  # postgres:// URL, a libpq keyword string, a YAML file in database.yml
  # style or an inline YAML string.
  module Config
    KEYS = {
      "host" => "host", "hostaddr" => "hostaddr", "port" => "port", "database" => "dbname", "dbname" => "dbname",
      "username" => "user", "user" => "user", "password" => "password", "sslmode" => "sslmode",
      "sslcert" => "sslcert", "sslkey" => "sslkey", "sslrootcert" => "sslrootcert",
      "connect_timeout" => "connect_timeout", "application_name" => "application_name", "options" => "options",
    }.freeze

    def self.conninfo(conf, env)
      return conf if conf.match?(/\Apostgres(ql)?:\/\//)
      return conf if conf.match?(/\A\s*\w+\s*=/)

      text = File.exist?(conf) ? expand_erb(File.read(conf)) : conf
      yaml = YAML.safe_load(text)
      raise Error, "invalid config: #{conf}" unless yaml.is_a?(Hash)

      h = yaml
      h = yaml[env] if yaml[env].is_a?(Hash)
      from_hash(h)
    end

    def self.from_hash(h)
      adapter = h["adapter"]
      if !adapter.nil? && !%w[postgresql postgis].include?(adapter.to_s)
        raise Error, "unsupported adapter: #{adapter}"
      end
      return h["url"].to_s unless h["url"].nil?

      parts = []
      h.keys.each do |k|
        key = KEYS[k.to_s]
        next if key.nil? || h[k].nil?

        v = h[k].to_s.gsub("\\", "\\\\\\\\").gsub("'", "\\\\'")
        parts << "#{key}='#{v}'"
      end
      parts.join(" ")
    end

    def self.expand_erb(text)
      text = text.gsub(/<%=\s*ENV\[["'](\w+)["']\]\s*%>/) { ENV[$1] || "" }
      text = text.gsub(/<%=\s*ENV\.fetch\(["'](\w+)["'],\s*["']([^"']*)["']\)\s*%>/) { ENV[$1] || $2 }
      raise Error, "ERB other than ENV[...] and ENV.fetch(...) is not supported in the config" if text.include?("<%")

      text
    end
  end
end
