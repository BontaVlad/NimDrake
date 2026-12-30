## Scenario benchmarks: opening databases and connections.
##
## Each NimDrake case `<x>_nim` has a floor `<x>_raw` with the same C calls
## (src/database.nim:209-228: `duckdb_open_ext` with the config handle;
## `connect` is `duckdb_connect`). Every timed body opens and closes, so the
## close cost is included on both sides.
##
## Cases:
##   open_memory   in-memory database + one connection, then close
##   open_disk_ro  the TPC-H SF0.1 file, read-only (config), + one connection
##   connect       one more connection to an open in-memory database
import std/tables
import ../../src/nimdrake
import ../tpch_data
import ./harness

# Make sure the TPC-H file exists (generated once by tpch_data).
block:
  let con = newDatabase().connect()
  con.loadTpch("0.1")
let tpchPath = tpchFile("0.1")
echo "DuckDB ", $duckdb_library_version(), ", file ", tpchPath

proc openMemoryNim() =
  let db = newDatabase()
  let con = db.connect()
  doAssert con.rawHandle != nil

proc openMemoryRaw() =
  var db: duckdb_database
  var con: duckdb_connection
  doAssert duckdb_open(nil, addr db) == DuckDBSuccess
  doAssert duckdb_connect(db, addr con) == DuckDBSuccess
  duckdb_disconnect(addr con)
  duckdb_close(addr db)

proc openDiskNim() =
  let db = newDatabase(tpchPath, newConfig({"access_mode": "READ_ONLY"}.toTable))
  let con = db.connect()
  doAssert con.rawHandle != nil

proc openDiskRaw() =
  var cfg: duckdb_config
  var db: duckdb_database
  var con: duckdb_connection
  var err: cstring
  doAssert duckdb_create_config(addr cfg) == DuckDBSuccess
  doAssert duckdb_set_config(cfg, "access_mode", "READ_ONLY") == DuckDBSuccess
  doAssert duckdb_open_ext(tpchPath.cstring, addr db, cfg, addr err) ==
    DuckDBSuccess
  doAssert duckdb_connect(db, addr con) == DuckDBSuccess
  duckdb_disconnect(addr con)
  duckdb_close(addr db)
  duckdb_destroy_config(addr cfg)

let sharedDb = newDatabase()
var rawDb: duckdb_database
doAssert duckdb_open(nil, addr rawDb) == DuckDBSuccess

proc connectNim() =
  let con = sharedDb.connect()
  doAssert con.rawHandle != nil

proc connectRaw() =
  var con: duckdb_connection
  doAssert duckdb_connect(rawDb, addr con) == DuckDBSuccess
  duckdb_disconnect(addr con)

# Startup check: the read-only file is the TPC-H data and rejects writes.
block:
  let db = newDatabase(tpchPath, newConfig({"access_mode": "READ_ONLY"}.toTable))
  let con = db.connect()
  doAssert con.value(int64, "SELECT count(*) FROM customer") == 15_000
  doAssertRaises(OperationError):
    con.execute("CREATE TABLE t (x INTEGER)")
openMemoryNim(); openMemoryRaw(); openDiskNim(); openDiskRaw()
connectNim(); connectRaw()

addCase("open_memory_nim", slow, openMemoryNim)
addCase("open_memory_raw", slow, openMemoryRaw)
addCase("open_disk_ro_nim", slow, openDiskNim)
addCase("open_disk_ro_raw", slow, openDiskRaw)
addCase("connect_nim", fast, connectNim)
addCase("connect_raw", fast, connectRaw)

runCases()
