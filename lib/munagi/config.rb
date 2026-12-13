module Munagi
  # Where to connect. For PostgreSQL only conninfo is used; for MySQL the
  # other fields.
  class ConnSpec
    attr_accessor :adapter, :conninfo, :host, :user, :password, :database, :port, :socket

    def initialize(adapter)
      @adapter = adapter
      @conninfo = ""
      @host = ""
      @user = ""
      @password = ""
      @database = ""
      @port = 0
      @socket = ""
    end

    def dialect
      @adapter == "mysql" ? MySQL.new : PostgreSQL.new
    end
  end

  # Turn the -c argument into a ConnSpec. It may be a URL
  # (postgres://, mysql2://, trilogy://), a libpq keyword string, a YAML
  # file in database.yml style or an inline YAML string.
  module Config
    PG_KEYS = {
      "host" => "host", "hostaddr" => "hostaddr", "port" => "port", "database" => "dbname", "dbname" => "dbname",
      "username" => "user", "user" => "user", "password" => "password", "sslmode" => "sslmode",
      "sslcert" => "sslcert", "sslkey" => "sslkey", "sslrootcert" => "sslrootcert",
      "connect_timeout" => "connect_timeout", "application_name" => "application_name", "options" => "options"
    }.freeze

    MYSQL_ADAPTERS = %w[mysql mysql2 trilogy].freeze
    PG_ADAPTERS = %w[postgresql postgres postgis].freeze

    def self.load(conf, env)
      return from_url(conf) if conf.match?(%r{\A[a-z0-9]+://})

      if conf.match?(/\A\s*\w+\s*=/)
        spec = ConnSpec.new("postgresql")
        spec.conninfo = conf
        return spec
      end

      file = File.exist?(conf)
      # Not a file, and not YAML of keys either: a file name, mistyped.
      raise Error, "#{conf}: file not found" if !file && !conf.include?(":")

      label = file ? conf : "the config"
      yaml = parse_yaml(file ? expand_erb(File.read(conf)) : conf, label)
      raise Error, "invalid config: #{conf}" unless yaml.is_a?(Hash)

      h = yaml
      if yaml[env].is_a?(Hash)
        h = yaml[env]
      elsif yaml.values.any?(Hash)
        # Settings by environment, as in database.yml, without this one.
        envs = yaml.keys.select { |k| yaml[k].is_a?(Hash) }.map(&:to_s)
        raise Error, "#{label}: environment `#{env}` is not defined (defined: #{envs.join(", ")}); give it with -E"
      end
      from_hash(h)
    end

    def self.parse_yaml(text, label)
      YAML.safe_load(text)
    rescue Psych::SyntaxError => e
      raise Error, "#{label}: invalid YAML: #{e.message.sub(/\A\(<unknown>\): /, "")}"
    end

    def self.from_url(url)
      m = url.match(%r{\A([a-z0-9]+)://(?:([^:@/]*)(?::([^@/]*))?@)?([^:/?]*)(?::(\d+))?(?:/([^?]*))?(?:\?(.*))?\z})
      raise Error, "invalid URL: #{url}" if m.nil?

      scheme = m[1]
      if PG_ADAPTERS.include?(scheme) || scheme == "postgres"
        spec = ConnSpec.new("postgresql")
        spec.conninfo = %w[postgresql postgres].include?(scheme) ? url : url.sub(/\A[a-z0-9]+:/, "postgres:")
        return spec
      end
      raise Error, "unsupported adapter: #{scheme}" unless MYSQL_ADAPTERS.include?(scheme)

      spec = ConnSpec.new("mysql")
      spec.user = decode(m[2] || "")
      spec.password = decode(m[3] || "")
      spec.host = decode(m[4] || "")
      spec.port = (m[5] || "0").to_i
      spec.database = decode(m[6] || "")
      (m[7] || "").split("&").each do |kv|
        k, v = kv.split("=", 2)
        spec.socket = decode(v || "") if k == "socket"
      end
      spec
    end

    def self.decode(s)
      s.gsub(/%([0-9A-Fa-f]{2})/) { ::Regexp.last_match(1).to_i(16).chr }
    end

    def self.from_hash(h)
      adapter = (h["adapter"] || "postgresql").to_s
      if MYSQL_ADAPTERS.include?(adapter)
        return from_url(h["url"].to_s) unless h["url"].nil?

        spec = ConnSpec.new("mysql")
        spec.host = (h["host"] || "").to_s
        spec.user = (h["username"] || h["user"] || "").to_s
        spec.password = (h["password"] || "").to_s
        spec.database = (h["database"] || "").to_s
        spec.port = (h["port"] || 0).to_s.to_i
        spec.socket = (h["socket"] || "").to_s
        return spec
      end
      raise Error, "unsupported adapter: #{adapter}" unless PG_ADAPTERS.include?(adapter)
      return from_url(h["url"].to_s) unless h["url"].nil?

      parts = []
      h.each_key do |k|
        key = PG_KEYS[k.to_s]
        next if key.nil? || h[k].nil?

        v = h[k].to_s.gsub("\\", "\\\\\\\\").gsub("'", "\\\\'")
        parts << "#{key}='#{v}'"
      end
      spec = ConnSpec.new("postgresql")
      spec.conninfo = parts.join(" ")
      spec
    end

    def self.expand_erb(text)
      text = text.gsub(/<%=\s*ENV\[["'](\w+)["']\]\s*%>/) { ENV[::Regexp.last_match(1)] || "" }
      text = text.gsub(/<%=\s*ENV\.fetch\(["'](\w+)["'],\s*["']([^"']*)["']\)\s*%>/) do
        ENV[::Regexp.last_match(1)] || ::Regexp.last_match(2)
      end
      raise Error, "ERB other than ENV[...] and ENV.fetch(...) is not supported in the config" if text.include?("<%")

      text
    end
  end
end
