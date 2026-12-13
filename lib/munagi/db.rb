module MunagiDB
  ffi_func :mdb_open_pg, [:str], :ptr
  ffi_func :mdb_open_mysql, [:str, :str, :str, :str, :int, :str], :ptr
  ffi_func :mdb_open_error, [], :str
  ffi_func :mdb_query, [:ptr, :str], :int
  ffi_func :mdb_error, [:ptr], :str
  ffi_func :mdb_nrows, [:ptr], :int
  ffi_func :mdb_nfields, [:ptr], :int
  ffi_func :mdb_fname, [:ptr, :int], :str
  ffi_func :mdb_value, [:ptr, :int, :int], :str
  ffi_func :mdb_isnull, [:ptr, :int, :int], :int
  ffi_func :mdb_close, [:ptr], :void
end

module Munagi
  class Row
    def initialize(values)
      @values = values
    end

    def [](key)
      @values[key]
    end

    def str(key)
      @values[key] || ""
    end
  end

  # A connection through libpq or libmysqlclient, loaded at run time.
  class DB
    def initialize(spec)
      @h = if spec.adapter == "mysql"
             MunagiDB.mdb_open_mysql(spec.host, spec.user, spec.password, spec.database, spec.port, spec.socket)
           else
             MunagiDB.mdb_open_pg(spec.conninfo)
           end
      raise Error, MunagiDB.mdb_open_error.strip if @h.nil?

      exec("SET NAMES utf8mb4") if spec.adapter == "mysql"
    end

    def query(sql)
      raise Error, MunagiDB.mdb_error(@h).strip if MunagiDB.mdb_query(@h, sql) != 0

      nf = MunagiDB.mdb_nfields(@h)
      names = []
      nf.times { |c| names << MunagiDB.mdb_fname(@h, c) }
      rows = []
      MunagiDB.mdb_nrows(@h).times do |r|
        values = {}
        nf.times do |c|
          values[names[c]] = MunagiDB.mdb_isnull(@h, r, c) == 1 ? nil : MunagiDB.mdb_value(@h, r, c)
        end
        rows << Row.new(values)
      end
      rows
    end

    def exec(sql)
      query(sql)
      nil
    end

    def close
      MunagiDB.mdb_close(@h)
    end
  end
end
