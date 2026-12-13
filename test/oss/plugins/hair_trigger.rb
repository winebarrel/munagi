# Turns create_trigger of the hair_trigger gem into the statements that
# create the trigger and its function. munagi runs them with every apply.
exit 1 unless ARGV == %w[call top] && ENV["MUNAGI_ADAPTER"] == "postgresql"

# The builder that create_trigger(...).on(...).before(...) ... calls.
class Trigger
  def initialize(name)
    @name = name
    @events = []
    @each = :row
  end

  def self.option(name, &)
    define_method(name) do |*args, &body|
      instance_exec(*args, &)
      @body = body.call unless body.nil?
      self
    end
  end

  option(:on) { |table| @table = table }
  option(:name) { |name| @name = name }
  option(:before) do |*events|
    @timing = "BEFORE"
    @events = events
  end
  option(:after) do |*events|
    @timing = "AFTER"
    @events = events
  end
  option(:for_each) { |each| @each = each }
  option(:declare) { |declare| @declare = declare }
  option(:new_as) { |name| @new_as = name }
  option(:old_as) { |name| @old_as = name }
  option(:of) { |*columns| @of = columns }
  option(:where) { |condition| @where = condition }
  option(:security) { |*| nil }
  option(:nowrap) { |*| nil }

  def statements
    returns = @timing == "BEFORE" && @each == :row ? "NEW" : "NULL"
    declare = @declare ? "DECLARE\n  #{@declare.chomp(";")};\n" : ""
    function = "CREATE OR REPLACE FUNCTION #{@name}() RETURNS trigger LANGUAGE plpgsql AS $$\n" \
               "#{declare}BEGIN\n#{@body.strip}\n  RETURN #{returns};\nEND;\n$$"
    events = @events.map { |e| e == :update && @of ? "UPDATE OF #{@of.join(", ")}" : e.to_s.upcase }.join(" OR ")
    referencing = [("NEW TABLE AS #{@new_as}" if @new_as), ("OLD TABLE AS #{@old_as}" if @old_as)].compact
    trigger = "CREATE OR REPLACE TRIGGER #{@name} #{@timing} #{events} ON #{@table}" +
              (referencing.empty? ? "" : " REFERENCING #{referencing.join(" ")}") +
              " FOR EACH #{@each.to_s.upcase}#{" WHEN (#{@where})" if @where} EXECUTE FUNCTION #{@name}()"
    [function, trigger]
  end
end

def create_trigger(name = nil, _options = {})
  Trigger.new(name)
end

trigger = eval($stdin.read, binding, "create_trigger") # rubocop:disable Security/Eval -- the statement comes from the Schemafile
trigger.statements.each { |s| puts "execute #{s.inspect}" }
