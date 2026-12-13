require "optparse"
require "yaml"
require "digest"

require_relative "lib/munagi/version"
require_relative "lib/munagi/ast"
require_relative "lib/munagi/util"
require_relative "lib/munagi/model"
require_relative "lib/munagi/dialect"
require_relative "lib/munagi/postgresql"
require_relative "lib/munagi/mysql"
require_relative "lib/munagi/dsl"
require_relative "lib/munagi/db"
require_relative "lib/munagi/dumper"
require_relative "lib/munagi/diff"
require_relative "lib/munagi/config"
require_relative "lib/munagi/cli"

exit Munagi::CLI.new(ARGV).run
