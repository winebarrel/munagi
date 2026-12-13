#!/usr/bin/env ruby
# Tests. Each YAML file in test/cases is one case:
#
#   test/cases/cli/*.yml         run without a database
#   test/cases/postgresql/*.yml  run against MUNAGI_TEST_PG_URL
#   test/cases/mysql/*.yml       run against MUNAGI_TEST_MYSQL_URL
#
# The database in each URL is dropped and recreated for every case; psql or
# mysql must be in PATH. Arguments are patterns that select cases by path.
#
#   MUNAGI_TEST_PG_URL=postgres://postgres:pass@127.0.0.1:5432/munagi_test
#   MUNAGI_TEST_MYSQL_URL=mysql2://root:pass@127.0.0.1:3306/munagi_test
#
# A case has these keys, all optional:
#
#   desc       what the case shows
#   files      files to write into the case's directory: { name: content }
#   from       a Schemafile applied before `to`
#   from_sql   SQL run before `to`, in place of `from`
#   to         a Schemafile. Without a database, `munagi diff -c URL from to`
#              must print `sql` and warn `warn`. With one, the dry-run of
#              applying `to` must print the same (or `database_sql`), the
#              apply must succeed, the next dry-run must find no change, and
#              the export must apply with no change.
#   flags      options for the commands above, such as [--drop-table]
#   sql, warn  the expected SQL and warnings; leave out sql to not check it
#   database_sql, database_warn  what the database gives, when it differs
#   exported   true: `munagi export` must print `to` exactly
#   steps      commands run after the above, each one of
#                run: <munagi arguments>  with status (default 0), stdout,
#                     stderr, stdout_match and stderr_match (regexps) and
#                     env; outputs not given are not checked
#                sql: <SQL run by psql or mysql>
#                file: { name: expected content } of files written so far
#
# Commands run in the case's directory. $URL, $HOST, $PORT, $USER,
# $PASSWORD and $DATABASE in files and steps are the database's, and
# $VERSION is munagi's.
require "yaml"
require "open3"
require "shellwords"
require "tmpdir"
require "fileutils"

ROOT = File.expand_path("..", __dir__)
MUNAGI = File.expand_path(ENV.fetch("MUNAGI", "munagi"), ROOT)
NO_SERVER = { "postgresql" => "postgres://127.0.0.1:1/none", "mysql" => "mysql2://127.0.0.1:1/none" }.freeze
KEYS = %w[desc files from from_sql to flags sql warn database_sql database_warn exported steps].freeze
STEP_KEYS = %w[run sql file status stdout stderr stdout_match stderr_match env].freeze
EXECUTE_HEADER = "-- execute statements (run on every apply)".freeze
VERSION = File.read(File.join(ROOT, "lib/munagi/version.rb"))[/VERSION = "(.+)"/, 1]

class Runner
  def initialize(patterns)
    @patterns = patterns
    @failed = 0
    @passed = 0
  end

  def run
    urls = { "postgresql" => ENV.fetch("MUNAGI_TEST_PG_URL", ""), "mysql" => ENV.fetch("MUNAGI_TEST_MYSQL_URL", "") }
    urls.transform_values! { |u| u.empty? ? nil : u }
    if urls.values.all?(&:nil?)
      warn "set MUNAGI_TEST_PG_URL and/or MUNAGI_TEST_MYSQL_URL"
      return 1
    end

    cases("cli").each { |f| run_case(f, nil, nil) }
    %w[postgresql mysql].each do |adapter|
      cases(adapter).each { |f| run_case(f, adapter, urls[adapter]) }
    end
    puts "#{@passed} passed, #{@failed} failed"
    @failed.zero? ? 0 : 1
  end

  private

  def cases(group)
    Dir[File.join(ROOT, "test/cases", group, "*.yml")].select do |f|
      @patterns.empty? || @patterns.any? { |p| f.include?(p) }
    end
  end

  def check(label, actual, expected)
    if actual == expected
      @passed += 1
      puts "ok - #{label}"
    else
      @failed += 1
      puts "not ok - #{label}"
      puts "  expected:", expected.to_s.gsub(/^/, "    ")
      puts "  actual:", actual.to_s.gsub(/^/, "    ")
    end
  end

  def run_case(file, adapter, url)
    name = file.delete_prefix("#{ROOT}/test/cases/").delete_suffix(".yml")
    c = YAML.safe_load_file(file)
    unknown = c.keys - KEYS
    raise "#{name}: unknown keys #{unknown}" unless unknown.empty?

    Dir.mktmpdir("munagi") do |dir|
      @dir = dir
      @vars = url.nil? ? {} : url_vars(url)
      @adapter = adapter
      @url = url
      write_files(c)
      if !adapter.nil? && c.key?("to") && !c.key?("from_sql")
        from = c.key?("from") ? "from.schema" : "empty.schema"
        diff_args = ["diff", "-c", NO_SERVER[adapter], *flags(c), from, "to.schema"]
        out, err, st = munagi(diff_args)
        check("#{name}: SQL from the Schemafiles", out, c["sql"]) if c.key?("sql")
        check("#{name}: warnings from the Schemafiles", err, c["warn"] || "")
        check("#{name}: diff exit status", st, out.empty? ? 0 : 1)
      end
      next if !adapter.nil? && url.nil?

      reset_db unless adapter.nil?
      against_database(name, c) if !adapter.nil? && c.key?("to")
      (c["steps"] || []).each_with_index { |s, i| run_step("#{name}: step #{i + 1}", s) }
    end
  end

  def flags(c)
    c["flags"] || []
  end

  def write_files(c)
    File.write(File.join(@dir, "empty.schema"), "")
    File.write(File.join(@dir, "from.schema"), c["from"]) if c.key?("from")
    File.write(File.join(@dir, "to.schema"), c["to"]) if c.key?("to")
    (c["files"] || {}).each do |f, content|
      path = File.join(@dir, f)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, expand(content))
    end
  end

  def against_database(name, c)
    if c.key?("from_sql")
      client(c["from_sql"])
    elsif c.key?("from")
      out, err, st = munagi(["apply", "-c", @url, "-f", "from.schema", *flags(c)])
      check("#{name}: apply from", st.zero? ? "ok" : out + err, "ok")
    end

    sql = c["database_sql"] || c["sql"]
    out, err, = munagi(["apply", "-c", @url, "-f", "to.schema", *flags(c), "--dry-run"])
    if c.key?("sql") || c.key?("database_sql")
      check("#{name}: SQL from the database", out, "Apply `to.schema` (dry-run)\n#{sql.empty? ? "No change\n" : sql}")
    end
    check("#{name}: warnings from the database", err, c["database_warn"] || c["warn"] || "")

    out, err, st = munagi(["apply", "-c", @url, "-f", "to.schema", *flags(c)])
    check("#{name}: apply", st.zero? ? "ok" : out + err, "ok")
    out, = munagi(["apply", "-c", @url, "-f", "to.schema", *flags(c), "--dry-run"])
    check("#{name}: apply is idempotent", schema_changes(out), "No change\n")

    out, = munagi(["export", "-c", @url])
    check("#{name}: export", out, c["to"]) if c["exported"]
    File.write(File.join(@dir, "exported.schema"), out)
    out, = munagi(["apply", "-c", @url, "-f", "exported.schema", "--dry-run"])
    check("#{name}: export round-trips", schema_changes(out), "No change\n")
  end

  # What a dry-run prints of the schema changes: the lines after the first,
  # up to the execute statements, which run on every apply.
  def schema_changes(out)
    lines = out.lines.drop(1)
    i = lines.index("#{EXECUTE_HEADER}\n")
    (i.nil? ? lines : lines.take(i)).join
  end

  def run_step(label, s)
    unknown = s.keys - STEP_KEYS
    raise "#{label}: unknown keys #{unknown}" unless unknown.empty?

    if s.key?("sql")
      client(s["sql"])
    elsif s.key?("run")
      args = Shellwords.split(expand(s["run"]))
      env = (s["env"] || {}).transform_values { |v| expand(v.to_s) }
      out, err, st = munagi(args, env)
      check("#{label}: munagi #{s["run"]}: status", st, s["status"] || 0)
      check("#{label}: munagi #{s["run"]}: stdout", out, expand(s["stdout"])) if s.key?("stdout")
      check("#{label}: munagi #{s["run"]}: stderr", err, expand(s["stderr"])) if s.key?("stderr")
      %w[stdout stderr].each do |k|
        next unless s.key?("#{k}_match")

        actual = k == "stdout" ? out : err
        check("#{label}: munagi #{s["run"]}: #{k} matches", actual.match?(Regexp.new(s["#{k}_match"])) ? s["#{k}_match"] : actual,
              s["#{k}_match"])
      end
    end
    (s["file"] || {}).each do |f, content|
      path = File.join(@dir, f)
      check("#{label}: file #{f}", File.exist?(path) ? File.read(path) : nil, expand(content))
    end
  end

  def munagi(args, env = {})
    out, err, st = Open3.capture3(env, MUNAGI, *args, chdir: @dir)
    [out, err, st.exitstatus]
  end

  def expand(s)
    return s if s.nil?

    s.gsub(/\$(URL|HOST|PORT|USER|PASSWORD|DATABASE|VERSION)\b/) do
      name = ::Regexp.last_match(1)
      # Without the database, its variables stay as written.
      name == "VERSION" ? VERSION : @vars.fetch(name, "$#{name}")
    end
  end

  def url_vars(url)
    m = url.match(%r{\A[a-z0-9]+://([^:@]*):([^@]*)@([^:/]*):(\d+)/(.+)\z}) or raise "cannot parse #{url}"
    { "URL" => url, "USER" => m[1], "PASSWORD" => m[2], "HOST" => m[3], "PORT" => m[4], "DATABASE" => m[5] }
  end

  def client(sql, database = @vars["DATABASE"])
    v = @vars
    cmd = if @adapter == "postgresql"
            ["psql", "-q", "-v", "ON_ERROR_STOP=1", "postgres://#{v["USER"]}:#{v["PASSWORD"]}@#{v["HOST"]}:#{v["PORT"]}/#{database}"]
          else
            ["mysql", "-u#{v["USER"]}", "-p#{v["PASSWORD"]}", "-h#{v["HOST"]}", "-P#{v["PORT"]}", *database]
          end
    _, err, st = Open3.capture3(*cmd, stdin_data: sql)
    raise "#{cmd[0]} failed: #{err}" unless st.success?
  end

  def reset_db
    db = @vars["DATABASE"]
    if @adapter == "postgresql"
      client("DROP DATABASE IF EXISTS \"#{db}\";\nCREATE DATABASE \"#{db}\";\n", "postgres")
    else
      client("DROP DATABASE IF EXISTS `#{db}`; CREATE DATABASE `#{db}`;", nil)
    end
  end
end

exit Runner.new(ARGV).run
