module Munagi
  def self.warn(msg)
    $stderr.puts "[WARN] #{msg}"
  end

  class CLI
    USAGE = <<~TEXT
      Usage: munagi <command> [options]

      Commands:
        apply    Apply the Schemafile to the database
        export   Export the database schema as a Schemafile
        diff     Show the SQL that turns SRC1 into SRC2 (munagi diff SRC1 SRC2)
        version  Show the version
    TEXT

    def initialize(argv)
      @argv = argv.dup
      @config = nil
      @env = "development"
      @file = "Schemafile"
      @output = nil
      @dry_run = false
      @drop_table = false
      @split = false
      @tables = []
      @ignore_tables = []
    end

    def run
      command = @argv.shift
      case command
      when "apply"
        parse_options
        apply
      when "export"
        parse_options
        export
      when "diff"
        parse_options
        diff
      when "version", "-v", "--version"
        puts "munagi #{VERSION}"
        0
      when nil, "help", "-h", "--help"
        puts USAGE
        0
      else
        $stderr.puts "[ERROR] unknown command: #{command}"
        $stderr.puts USAGE
        1
      end
    rescue Error, OptionParser::ParseError => e
      $stderr.puts "[ERROR] #{e.message}"
      1
    end

    private

    def parse_options
      OptionParser.new do |o|
        o.banner = "Usage: munagi #{'<command>'} [options]"
        o.on("-c", "--config CONF_OR_FILE", "database.yml, YAML string or postgres:// URL") { |v| @config = v }
        o.on("-E", "--env ENVIRONMENT", "environment in the config (default: development)") { |v| @env = v }
        o.on("-f", "--file SCHEMAFILE", "Schemafile to apply (default: Schemafile)") { |v| @file = v }
        o.on("-o", "--output SCHEMAFILE", "file to export to (default: stdout)") { |v| @output = v }
        o.on("--dry-run", "show the SQL without running it") { @dry_run = true }
        o.on("--drop-table", "drop tables missing from the Schemafile") { @drop_table = true }
        o.on("--split", "export each table to its own file") { @split = true }
        o.on("-t", "--tables TABLES", Array, "only these tables") { |v| @tables = v }
        o.on("--ignore-tables REGEX_LIST", Array, "skip tables matching these regexps") { |v| @ignore_tables = v }
      end.parse!(@argv)
    end

    def connect
      raise Error, "-c (--config) is required" if @config.nil?

      PG.new(Config.conninfo(@config, @env))
    end

    def load_db(pg)
      s = Introspect.load(pg)
      s.filter!(@tables, @ignore_tables)
      s
    end

    def load_dsl(path)
      raise Error, "No Schemafile found (looking for: #{path})" unless File.exist?(path)

      s = DSL.load(path)
      s.filter!(@tables, @ignore_tables)
      s
    end

    def apply
      to = load_dsl(@file)
      pg = connect
      begin
        from = load_db(pg)
        sqls = Diff.statements(from, to, @drop_table)
        puts "Apply `#{@file}`#{@dry_run ? ' (dry-run)' : ''}"
        puts "No change" if sqls.empty?

        unless sqls.empty?
          pg.exec("BEGIN") unless @dry_run
          begin
            sqls.each do |sql|
              puts "#{sql};"
              pg.exec(sql) unless @dry_run
            end
            pg.exec("COMMIT") unless @dry_run
          rescue Error => e
            pg.exec("ROLLBACK")
            raise e
          end
        end

        to.executes.each do |sql|
          puts "#{sql.strip};"
          pg.exec(sql) unless @dry_run
        end
      ensure
        pg.close
      end
      0
    end

    def export
      pg = connect
      begin
        schema = load_db(pg)
      ensure
        pg.close
      end

      if @split
        export_split(schema)
      elsif @output.nil?
        print Dumper.dump(schema)
      else
        puts "Export Schema to `#{@output}`"
        File.write(@output, Dumper.dump(schema))
      end
      0
    end

    def export_split(schema)
      out = @output || "Schemafile"
      dir = File.dirname(out)
      puts "Export Schema"
      lines = schema.extensions.map { |e| "enable_extension #{e.inspect}" }
      lines << "" unless lines.empty?
      schema.table_names.each do |name|
        file = "#{name}.schema"
        body = [Dumper.dump_table(schema.tables[name])]
        fks = Dumper.foreign_keys_of(schema, name)
        body << fks.map { |fk| Dumper.dump_foreign_key(fk) }.join("\n") unless fks.empty?
        puts "  write `#{File.join(dir, file)}`"
        File.write(File.join(dir, file), body.join("\n\n") + "\n")
        lines << "require #{file.inspect}"
      end
      puts "  write `#{out}`"
      File.write(out, lines.join("\n") + "\n")
    end

    def diff
      raise Error, "diff needs two sources: munagi diff SRC1 SRC2" if @argv.length != 2

      from = load_source(@argv[0])
      to = load_source(@argv[1])
      sqls = Diff.statements(from, to, @drop_table)
      sqls.each { |sql| puts "#{sql};" }
      sqls.empty? ? 0 : 1
    end

    def load_source(src)
      return load_dsl(src) if File.exist?(src) && !src.match?(/\.ya?ml\z/)

      @config = src
      pg = connect
      begin
        load_db(pg)
      ensure
        pg.close
      end
    end
  end
end
