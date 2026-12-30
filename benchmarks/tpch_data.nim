## Shared TPC-H data for the benchmarks. The first run generates it once with
## the tpch extension into a DuckDB file (nimcache/tpch-sf<sf>.duckdb, or
## $NIMDRAKE_TPCH_DB); every run then copies the tables into its own
## in-memory database, so timings match data made by `CALL dbgen` in memory.
import std/os
import ../src/nimdrake

const TpchTables* = ["customer", "lineitem", "nation", "orders", "part",
  "partsupp", "region", "supplier"]

proc loadTpchExtension*(con: Connection) =
  ## Loads tpch, unless it is linked into libduckdb.
  var builtIn = false
  for chunk in con.execute(
      "SELECT loaded FROM duckdb_extensions() WHERE extension_name = 'tpch'"):
    let v = chunk.vector(0).bindAs(DuckType.Boolean)
    builtIn = v.len > 0 and v[0]
  if not builtIn:
    con.execute("INSTALL tpch")
    con.execute("LOAD tpch")

proc tpchFile*(sf: string): string =
  getEnv("NIMDRAKE_TPCH_DB",
    currentSourcePath.parentDir.parentDir / "nimcache" / ("tpch-sf" & sf & ".duckdb"))

proc generateTpchFile(path, sf: string) =
  createDir(path.parentDir)
  let tmp = path & ".tmp"
  removeFile(tmp)
  removeFile(tmp & ".wal")
  block:
    let fcon = newDatabase(tmp).connect()
    fcon.loadTpchExtension()
    fcon.execute("CALL dbgen(sf = " & sf & ")")
    fcon.execute("CHECKPOINT")
  # The connection and database are closed at the end of the block.
  removeFile(tmp & ".wal")
  moveFile(tmp, path)

proc loadTpch*(con: Connection, sf = "0.1") =
  ## Fills `con`'s database with in-memory copies of the TPC-H tables.
  let path = tpchFile(sf)
  if not fileExists(path):
    generateTpchFile(path, sf)
  con.execute("ATTACH '" & path & "' AS tpch_src (READ_ONLY)")
  for t in TpchTables:
    con.execute("CREATE TABLE " & t & " AS FROM tpch_src." & t)
  con.execute("DETACH tpch_src")
