require "optparse"
require "yaml"
require "digest"
require "open3"

require_relative "lib/munagi/version"
require_relative "lib/munagi/ast"
require_relative "lib/munagi/util"
require_relative "lib/munagi/model"
require_relative "lib/munagi/dialect"
require_relative "lib/munagi/postgresql"
require_relative "lib/munagi/mysql"
require_relative "lib/munagi/plugin"
require_relative "lib/munagi/dsl"
require_relative "lib/munagi/db"
require_relative "lib/munagi/dumper"
require_relative "lib/munagi/diff"
require_relative "lib/munagi/config"
require_relative "lib/munagi/cli"

# Keep the SQL printed before an error in order with it, also in a pipe.
$stdout.sync = true
exit Munagi::CLI.new(ARGV).run
