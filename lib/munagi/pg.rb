module LibPQ
  ffi_func :PQconnectdb, [:str], :ptr
  ffi_func :PQstatus, [:ptr], :int
  ffi_func :PQerrorMessage, [:ptr], :str
  ffi_func :PQexec, [:ptr, :str], :ptr
  ffi_func :PQresultStatus, [:ptr], :int
  ffi_func :PQresultErrorMessage, [:ptr], :str
  ffi_func :PQntuples, [:ptr], :int
  ffi_func :PQnfields, [:ptr], :int
  ffi_func :PQfname, [:ptr, :int], :str
  ffi_func :PQgetvalue, [:ptr, :int, :int], :str
  ffi_func :PQgetisnull, [:ptr, :int, :int], :int
  ffi_func :PQclear, [:ptr], :void
  ffi_func :PQfinish, [:ptr], :void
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

  class PG
    PGRES_COMMAND_OK = 1
    PGRES_TUPLES_OK = 2

    def initialize(conninfo)
      @conn = LibPQ.PQconnectdb(conninfo)
      return if LibPQ.PQstatus(@conn) == 0

      msg = LibPQ.PQerrorMessage(@conn).strip
      LibPQ.PQfinish(@conn)
      raise Error, msg
    end

    def query(sql)
      res = LibPQ.PQexec(@conn, sql)
      st = LibPQ.PQresultStatus(res)
      if st != PGRES_COMMAND_OK && st != PGRES_TUPLES_OK
        msg = LibPQ.PQresultErrorMessage(res).strip
        LibPQ.PQclear(res)
        raise Error, msg
      end

      rows = []
      nf = LibPQ.PQnfields(res)
      names = []
      nf.times { |c| names << LibPQ.PQfname(res, c) }
      LibPQ.PQntuples(res).times do |r|
        values = {}
        nf.times do |c|
          values[names[c]] = LibPQ.PQgetisnull(res, r, c) == 1 ? nil : LibPQ.PQgetvalue(res, r, c)
        end
        rows << Row.new(values)
      end
      LibPQ.PQclear(res)
      rows
    end

    def exec(sql)
      query(sql)
      nil
    end

    def close
      LibPQ.PQfinish(@conn)
    end
  end
end
