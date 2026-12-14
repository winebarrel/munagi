#!/usr/bin/env ruby
# Tests with the db/schema.rb of open source Rails applications. Each YAML
# file in test/oss is one application:
#
#   desc     what the application is
#   repo     the GitHub repository, such as mastodon/mastodon
#   ref      the commit to take the schema from. Give a commit hash, so that
#            a change upstream does not change the test
#   path     the schema in the repository (default: db/schema.rb)
#   adapter  postgresql or mysql
#   plugins  munagi plugins in test/oss/plugins that the schema needs, for
#            what the application adds to Rails
#   setup_sql  SQL run in the empty database before the schema is applied,
#            for what the application creates outside db/schema.rb, such
#            as a function that a column default calls
#   pending  why munagi cannot apply the schema yet. The case still runs, but
#            a failure is not counted; a pass is, so that the key is removed
#            once munagi supports the schema
#
# The schema is downloaded on every run. It is applied to an empty database,
# the next dry-run must find no change, and the export must apply with no
# change. The databases are given as in test/run.rb:
#
#   MUNAGI_TEST_PG_URL=postgres://postgres:pass@127.0.0.1:5432/munagi_test
#   MUNAGI_TEST_MYSQL_URL=mysql2://root:pass@127.0.0.1:3306/munagi_test
#
# Arguments are patterns that select cases by name.
require "yaml"
require "open3"
require "tmpdir"
require "net/http"
require "uri"

ROOT = File.expand_path("..", __dir__)
MUNAGI = File.expand_path(ENV.fetch("MUNAGI", "munagi"), ROOT)
KEYS = %w[desc repo ref path adapter plugins setup_sql pending].freeze
EXECUTE_HEADER = "-- execute statements (run on every apply)".freeze
URL_ENV = { "postgresql" => "MUNAGI_TEST_PG_URL", "mysql" => "MUNAGI_TEST_MYSQL_URL" }.freeze

class OssRunner
  def initialize(patterns)
    @patterns = patterns
    @counts = Hash.new(0)
  end

  def run
    urls = URL_ENV.transform_values { |e| ENV.fetch(e, "").then { |u| u.empty? ? nil : u } }
    if urls.values.all?(&:nil?)
      warn "set MUNAGI_TEST_PG_URL and/or MUNAGI_TEST_MYSQL_URL"
      return 1
    end

    cases.each do |file|
      name = File.basename(file, ".yml")
      c = load_case(name, file)
      url = urls[c["adapter"]]
      if url.nil?
        @counts[:skipped] += 1
        puts "skip - #{name}: #{URL_ENV[c["adapter"]]} is not set"
        next
      end
      run_case(name, c, url)
    end
    puts @counts.values_at(:passed, :failed, :pending, :skipped)
                .zip(%w[passed failed pending skipped]).map { |n, l| "#{n} #{l}" }.join(", ")
    @counts[:failed].zero? ? 0 : 1
  end

  private

  def cases
    Dir[File.join(ROOT, "test/oss/*.yml")].select do |f|
      @patterns.empty? || @patterns.any? { |p| File.basename(f, ".yml").include?(p) }
    end
  end

  def load_case(name, file)
    c = YAML.safe_load_file(file)
    unknown = c.keys - KEYS
    raise "#{name}: unknown keys #{unknown}" unless unknown.empty?
    raise "#{name}: repo and ref are required" unless c["repo"] && c["ref"]
    raise "#{name}: unknown adapter #{c["adapter"].inspect}" unless URL_ENV.key?(c["adapter"])

    c
  end

  def run_case(name, c, url)
    error = Dir.mktmpdir("munagi-oss") do |dir|
      @dir = dir
      File.write(File.join(dir, "Schemafile"), download(c))
      reset_db(c["adapter"], url)
      client(c["adapter"], url, c["setup_sql"], use_db: true) if c["setup_sql"]
      check(url, (c["plugins"] || []).flat_map { |p| ["--plugin", File.join(ROOT, "test/oss/plugins", p)] })
    end
    report(name, c["pending"], error)
  end

  # Returns nil when the schema applies, round-trips and is idempotent,
  # otherwise what went wrong.
  def check(url, plugins)
    out, err, st = munagi("apply", "-c", url, "-f", "Schemafile", *plugins)
    return "apply failed:\n#{tail(out + err)}" unless st.zero?

    out, err, = munagi("apply", "-c", url, "-f", "Schemafile", "--dry-run", *plugins)
    return "apply is not idempotent:\n#{tail(out + err)}" unless schema_changes(out) == "-- No change\n"

    out, err, st = munagi("export", "-c", url, "-o", "exported.schema")
    return "export failed:\n#{tail(out + err)}" unless st.zero?

    out, err, = munagi("apply", "-c", url, "-f", "exported.schema", "--dry-run")
    return "export does not round-trip:\n#{tail(out + err)}" unless schema_changes(out) == "-- No change\n"

    nil
  end

  # What a dry-run prints of the schema changes: the lines after the first,
  # up to the execute statements, which run on every apply.
  def schema_changes(out)
    lines = out.lines.drop(1)
    i = lines.index("#{EXECUTE_HEADER}\n")
    (i.nil? ? lines : lines.take(i)).join
  end

  def report(name, pending, error)
    if pending
      if error
        @counts[:pending] += 1
        puts "pending - #{name}: #{pending}"
      else
        @counts[:failed] += 1
        puts "not ok - #{name}: passes now; remove `pending`"
      end
    elsif error
      @counts[:failed] += 1
      puts "not ok - #{name}: #{error.gsub(/\n(?=.)/, "\n    ")}"
    else
      @counts[:passed] += 1
      puts "ok - #{name}"
    end
  end

  def tail(s, n = 20)
    s.lines.last(n).join
  end

  def download(c)
    uri = URI("https://raw.githubusercontent.com/#{c["repo"]}/#{c["ref"]}/#{c["path"] || "db/schema.rb"}")
    3.times do |i|
      res = Net::HTTP.get_response(uri)
      return res.body if res.is_a?(Net::HTTPSuccess)
      raise "#{uri}: #{res.code}" if res.is_a?(Net::HTTPClientError)

      sleep(2**i)
    end
    raise "#{uri}: download failed"
  end

  def munagi(*)
    out, err, st = Open3.capture3(MUNAGI, *, chdir: @dir)
    [out, err, st.exitstatus]
  end

  def reset_db(adapter, url)
    db = url_parts(url).last
    sql = if adapter == "postgresql"
            "DROP DATABASE IF EXISTS \"#{db}\";\nCREATE DATABASE \"#{db}\";\n"
          else
            "DROP DATABASE IF EXISTS `#{db}`; CREATE DATABASE `#{db}`;"
          end
    client(adapter, url, sql, use_db: false)
  end

  # Run SQL with psql or mysql, in the URL's database or, with use_db
  # false, in none (postgres on PostgreSQL).
  def client(adapter, url, sql, use_db:)
    user, password, host, port, db = url_parts(url)
    cmd = if adapter == "postgresql"
            ["psql", "-q", "-v", "ON_ERROR_STOP=1", "postgres://#{user}:#{password}@#{host}:#{port}/#{use_db ? db : "postgres"}"]
          else
            ["mysql", "-u#{user}", "-p#{password}", "-h#{host}", "-P#{port}", *(use_db ? [db] : [])]
          end
    _, err, st = Open3.capture3(*cmd, stdin_data: sql)
    raise "#{cmd[0]} failed: #{err}" unless st.success?
  end

  def url_parts(url)
    m = url.match(%r{\A[a-z0-9]+://([^:@]*):([^@]*)@([^:/]*):(\d+)/(.+)\z}) or raise "cannot parse #{url}"
    m.captures
  end
end

exit OssRunner.new(ARGV).run
