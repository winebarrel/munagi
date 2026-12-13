module Munagi
  # Plugins extend the Schemafile with what munagi does not know. A plugin
  # is a program, run with `ruby` when its name ends in .rb, and given in
  # MUNAGI_ADAPTER the adapter, postgresql or mysql:
  #
  #   PLUGIN type NAME         print the SQL type of the column type NAME
  #   PLUGIN call top          read a statement of the Schemafile, and
  #   PLUGIN call table NAME   print the Schemafile that replaces it; at the
  #                            top level or in the body of table NAME
  #
  # A plugin exits with 1 to leave the request to the next plugin. The
  # Schemafile cannot name plugins; only the command line can.
  class Plugins
    def initialize(files, adapter)
      @files = files
      @adapter = adapter
      @types = {}
    end

    def empty?
      @files.empty?
    end

    # The SQL type for the column type `name`, or nil.
    def type(name)
      return nil if @files.empty?

      @types[name] = run(["type", name], "") unless @types.key?(name)
      @types[name]&.strip
    end

    # The Schemafile that replaces the statement `source`, or nil.
    def expand(args, source)
      return nil if @files.empty?

      run(["call"] + args, source)
    end

    private

    def run(args, input)
      @files.each do |f|
        cmd = f.end_with?(".rb") ? [ENV.fetch("MUNAGI_RUBY", "ruby"), f] : [f]
        begin
          out, err, st = Open3.capture3({ "MUNAGI_ADAPTER" => @adapter }, *cmd, *args, stdin_data: input)
        rescue SystemCallError => e
          raise Error, "plugin #{f}: #{e.message}"
        end
        $stderr.print err
        raise Error, "plugin #{f} was killed by a signal" if st.exitstatus.nil?
        return out if st.exitstatus.zero? && !out.strip.empty?
        next if [0, 1].include?(st.exitstatus)

        raise Error, "plugin #{f} failed with status #{st.exitstatus}"
      end
      nil
    end
  end
end
