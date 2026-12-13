module Munagi
  def self.warn(msg)
    $stderr.puts "[WARN] #{msg}" # rubocop:disable Style/StderrPuts -- Kernel#warn would call this method
  end

  class CLI
    USAGE = <<~TEXT.freeze
      Usage: munagi <command> [options]

      Commands:
        apply    Apply the Schemafile to the database
        export   Export the database schema as a Schemafile
        diff     Show the SQL that turns SRC1 into SRC2 (munagi diff SRC1 SRC2)
        version  Show the version
    TEXT

    # Heads the execute statements in the output of apply. They are not
    # compared with the database and run on every apply, so they are kept
    # apart from the changes, after "No change" too.
    EXECUTE_HEADER = "-- execute statements (run on every apply)".freeze

    def initialize(argv)
      @argv = argv.dup
      # -c and -E default to MUNAGI_CONFIG and MUNAGI_ENV; empty is unset.
      @config = env_var("MUNAGI_CONFIG")
      @env = env_var("MUNAGI_ENV") || "development"
      @file = "Schemafile"
      @output = nil
      @dry_run = false
      @drop_table = false
      @allow_pk_change = false
      @split = false
      @tables = []
      @ignore_tables = []
      @plugins = []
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
        warn "[ERROR] unknown command: #{command}"
        warn USAGE
        1
      end
    rescue Error, OptionParser::ParseError => e
      warn "[ERROR] #{e.message}"
      1
    end

    private

    def env_var(name)
      v = ENV.fetch(name, "")
      v.empty? ? nil : v
    end

    def parse_options
      OptionParser.new do |o|
        o.banner = "Usage: munagi <command> [options]"
        o.on("-c", "--config CONF_OR_FILE", "database.yml, YAML string or postgres:// URL (default: $MUNAGI_CONFIG)") { |v| @config = v }
        o.on("-E", "--env ENVIRONMENT", "environment in the config (default: $MUNAGI_ENV or development)") { |v| @env = v }
        o.on("-f", "--file SCHEMAFILE", "Schemafile to apply (default: Schemafile)") { |v| @file = v }
        o.on("-o", "--output SCHEMAFILE", "file to export to (default: stdout)") { |v| @output = v }
        o.on("--dry-run", "show the SQL without running it") { @dry_run = true }
        o.on("--drop-table", "drop tables missing from the Schemafile") { @drop_table = true }
        o.on("--allow-pk-change", "change primary keys") { @allow_pk_change = true }
        o.on("--split", "export each table to its own file") { @split = true }
        o.on("-t", "--tables TABLES", Array, "only these tables") { |v| @tables = v }
        o.on("--ignore-tables REGEX_LIST", Array, "skip tables matching these regexps") { |v| @ignore_tables = v }
        o.on("--plugin FILE", "extend the Schemafile with this program (may be repeated)") { |v| @plugins << v }
      end.parse!(@argv)
    end

    def spec
      raise Error, "-c (--config) or MUNAGI_CONFIG is required" if @config.nil?

      Config.load(@config, @env)
    end

    # dsl is the Schemafile it is compared with, whose queries and
    # expressions are put in the database's layout where they are the same.
    def load_db(spec, dsl = nil)
      db = DB.new(spec)
      begin
        s = spec.dialect.introspect(db)
        spec.dialect.normalize(db, s, dsl) unless dsl.nil?
      ensure
        db.close
      end
      s.filter!(@tables, @ignore_tables)
      s
    end

    def load_dsl(dialect, path)
      raise Error, "No Schemafile found (looking for: #{path})" unless File.exist?(path)

      s = DSL.load(dialect, path, Plugins.new(@plugins, dialect.name))
      s.filter!(@tables, @ignore_tables)
      s
    end

    def apply
      sp = spec
      dialect = sp.dialect
      to = load_dsl(dialect, @file)
      from = load_db(sp, to)
      dialect.allow_pk_change = @allow_pk_change
      diff = Diff.new(dialect, from, to, @drop_table)
      sqls = diff.statements
      puts "Apply `#{@file}`#{" (dry-run)" if @dry_run}"
      puts "No change" if sqls.empty?
      if @dry_run
        sqls.each { |sql| puts "#{sql};" }
        puts EXECUTE_HEADER unless to.executes.empty?
        to.executes.each { |sql| puts "#{Util.strip_sql(sql)};" }
        return 0
      end

      db = DB.new(sp)
      begin
        tx = dialect.transactional? && !sqls.empty?
        db.exec("BEGIN") if tx
        begin
          sqls.each_with_index do |sql, i|
            puts "#{sql};"
            note = if tx
                     "The changes are rolled back."
                   elsif i.positive?
                     "The statements before it were run and are kept: #{dialect.name} cannot roll back DDL."
                   end
            exec_statement(db, sql, diff.origins[i], note)
          end
          db.exec("COMMIT") if tx
        rescue Error => e
          db.exec("ROLLBACK") if tx
          raise e
        end

        puts EXECUTE_HEADER unless to.executes.empty?
        to.executes.each_with_index do |sql, i|
          puts "#{Util.strip_sql(sql)};"
          note = sqls.empty? && i.zero? ? nil : "The statements before it were run."
          exec_statement(db, sql, to.execute_sources[i], note)
        end
      ensure
        db.close
      end
      0
    end

    # A failed statement is reported with where the Schemafile asks for it
    # and what became of the statements before it.
    def exec_statement(db, sql, origin, note)
      db.exec(sql)
    rescue Error => e
      msg = origin.nil? ? e.message : "#{origin}: #{e.message}"
      raise Error, note.nil? ? msg : "#{msg}\n#{note}"
    end

    def export
      sp = spec
      schema = load_db(sp)
      dumper = Dumper.new(sp.dialect)

      if @split
        export_split(dumper, schema)
      elsif @output.nil?
        print dumper.dump(schema)
      else
        puts "Export Schema to `#{@output}`"
        File.write(@output, dumper.dump(schema))
      end
      0
    end

    def export_split(dumper, schema)
      out = @output || "Schemafile"
      dir = File.dirname(out)
      puts "Export Schema"
      lines = schema.extensions.map { |e| "enable_extension #{e.inspect}" }
      lines << "" unless lines.empty?
      unless schema.enums.empty?
        lines.concat(dumper.enums(schema))
        lines << ""
      end
      schema.table_names.each do |name|
        file = "#{name}.schema"
        body = [dumper.dump_table(schema.tables[name])]
        fks = dumper.foreign_keys_of(schema, name)
        body << fks.map { |fk| dumper.dump_foreign_key(fk) }.join("\n") unless fks.empty?
        puts "  write `#{File.join(dir, file)}`"
        File.write(File.join(dir, file), body.join("\n\n") + "\n")
        lines << "require #{file.inspect}"
      end
      lines << "" << dumper.dump_partitions(schema).join("\n") unless schema.partitions.empty?
      dumper.view_order(schema).each { |name| lines << "" << dumper.dump_view(schema.views[name]) }
      puts "  write `#{out}`"
      File.write(out, lines.join("\n") + "\n")
    end

    def diff
      raise Error, "diff needs two sources: munagi diff SRC1 SRC2" if @argv.length != 2

      specs = @argv.map { |src| dsl_source?(src) ? nil : Config.load(src, @env) }
      db_spec = specs.compact.first
      dialect = if !db_spec.nil?
                  db_spec.dialect
                elsif !@config.nil?
                  spec.dialect
                else
                  raise Error, "two Schemafiles need -c or MUNAGI_CONFIG to tell the database type"
                end

      from = specs[0].nil? ? load_dsl(dialect, @argv[0]) : nil
      to = specs[1].nil? ? load_dsl(dialect, @argv[1]) : nil
      from = load_db(specs[0], to) if from.nil?
      to = load_db(specs[1], from) if to.nil?
      dialect.allow_pk_change = @allow_pk_change
      sqls = Diff.statements(dialect, from, to, @drop_table)
      sqls.each { |sql| puts "#{sql};" }
      sqls.empty? ? 0 : 1
    end

    def dsl_source?(src)
      File.exist?(src) && !src.match?(/\.ya?ml\z/)
    end
  end
end
