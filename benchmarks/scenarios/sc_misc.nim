## Scenario benchmarks: types, catalog, profiling and niche features. TPC-H
## SF0.1 in memory.
##
## Floors use the same C calls or SQL NimDrake sends:
##   create_type      createType(Mood, orReplace = true)  vs  duckdb_query of
##                    the same CREATE OR REPLACE TYPE ... AS ENUM
##   table_desc       newTableDescription + every column name  vs
##                    duckdb_table_description_create_ext + get_column_name
##                    (src/catalog.nim:84-118)
##   table_exists     tableExists  vs  the same catalog query, prepared once
##                    (src/ddl.nim:399-410)
##   profiling        a query inside withProfiling  vs  the same query
##                    without it (both NimDrake; the cost of profiling)
##   replacement_scan `FROM "1000"` resolved by a Nim replacement scan to
##                    range(1000)  vs  `FROM range(1000)`
##   cast             CAST to a type alias through a Nim cast function over
##                    ~300k strings  vs  the built-in CAST to BIGINT
import std/strutils
import ../../src/nimdrake
import ../tpch_data
import ./[harness, rawc]

type
  Mood = enum
    happy, sad, curious

const
  MoodDdl = "CREATE OR REPLACE TYPE mood_raw AS ENUM ('happy', 'sad', 'curious')"
  ExistsSql = "SELECT count(*) > 0 FROM duckdb_tables() " &
    "WHERE database_name = current_database() AND NOT internal " &
    "AND lower(schema_name) = lower($schema) " &
    "AND lower(table_name) = lower($name)"
  ProfiledSql = "SELECT c_mktsegment, count(*), sum(c_acctbal) FROM customer " &
    "GROUP BY c_mktsegment ORDER BY c_mktsegment"

echo "DuckDB ", $duckdb_library_version()
let db = newDatabase()
let con = db.connect()
let rawCon = db.connect()
con.loadTpch("0.1")
con.execute("CREATE TABLE ids AS SELECT l_orderkey::VARCHAR AS s FROM lineitem " &
  "WHERE l_orderkey <= 300000")

# --- create type -------------------------------------------------------------

proc createTypeNim() = discard con.createType(Mood, "mood", orReplace = true)
proc createTypeRaw() = rawExec(rawCon, MoodDdl)

# --- catalog -----------------------------------------------------------------

proc tableDescNim(): seq[string] =
  let td = con.newTableDescription("customer")
  for i in 0 ..< td.columnCount:
    result.add td.columnName(i)

proc tableDescRaw(): seq[string] =
  var td: duckdb_table_description
  doAssert duckdb_table_description_create_ext(rawCon.rawHandle, nil, nil,
    "customer", addr td) == DuckDBSuccess
  for i in 0 ..< int(duckdb_table_description_get_column_count(td)):
    let cs = duckdb_table_description_get_column_name(td, i.idx_t)
    result.add $cs
    duckdb_free(cast[pointer](cs))
  duckdb_table_description_destroy(addr td)

let existsStmt = rawPrepare(rawCon, ExistsSql)
proc tableExistsNim(): bool = con.tableExists("customer")
proc tableExistsRaw(): bool =
  # Named parameters: $name is 1 and $schema is 2 in DuckDB's order of
  # first appearance? Bind by name to be safe.
  var idx: idx_t
  doAssert duckdb_bind_parameter_index(existsStmt, addr idx, "schema") == DuckDBSuccess
  doAssert duckdb_bind_varchar(existsStmt, idx, "main") == DuckDBSuccess
  doAssert duckdb_bind_parameter_index(existsStmt, addr idx, "name") == DuckDBSuccess
  doAssert duckdb_bind_varchar(existsStmt, idx, "customer") == DuckDBSuccess
  var res: duckdb_result
  checkExecuted(duckdb_execute_prepared(existsStmt, addr res), res)
  var chunk = duckdb_fetch_chunk(res)
  result = cast[ptr bool](duckdb_vector_get_data(
    duckdb_data_chunk_get_vector(chunk, 0)))[]
  duckdb_destroy_data_chunk(addr chunk)
  duckdb_destroy_result(addr res)

# --- profiling ---------------------------------------------------------------

proc profiledNim(): string =
  con.withProfiling:
    result = $con.execute(ProfiledSql)
proc plainNim(): string = $con.execute(ProfiledSql)

# --- replacement scan and cast ------------------------------------------------------

proc numberScan(info: ReplacementScanInfo, tableName: string, data: pointer) =
  if tableName.len > 0 and tableName.allCharsInSet({'0'..'9'}):
    info.setFunctionName("range")
    info.addParameter(parseInt(tableName).int64)
registerReplacementScan(db, numberScan)

proc replacementNim(): int64 = con.value(int64, """SELECT count(*) FROM "1000"""")
proc replacementDirect(): int64 = con.value(int64, "SELECT count(*) FROM range(1000)")

proc parseId(s: string): int64 = parseBiggestInt(s)
let orderId = con.createAliasType("order_id", "BIGINT", orReplace = true)
con.registerCast(newLogicalType(DuckType.Varchar), orderId, f = parseId)

proc castNim(): int64 =
  con.value(int64, "SELECT sum(CAST(s AS order_id))::BIGINT FROM ids")
proc castBuiltin(): int64 =
  con.value(int64, "SELECT sum(CAST(s AS BIGINT))::BIGINT FROM ids")

# --- startup checks ----------------------------------------------------------

createTypeNim(); createTypeRaw()
doAssert con.value(string, "SELECT enum_range(NULL::mood)::VARCHAR") ==
  con.value(string, "SELECT enum_range(NULL::mood_raw)::VARCHAR")
doAssert tableDescNim() == tableDescRaw() and tableDescRaw().len == 8
doAssert tableExistsNim() and tableExistsRaw()
doAssert profiledNim() == plainNim()
doAssert replacementNim() == 1000 and replacementDirect() == 1000
doAssert castNim() == castBuiltin() and castBuiltin() > 0

addCase("create_type_nim", fast, createTypeNim)
addCase("create_type_raw", fast, createTypeRaw)
addCase("table_desc_nim", fast, proc() = (var v = tableDescNim(); blackBox(v)))
addCase("table_desc_raw", fast, proc() = (var v = tableDescRaw(); blackBox(v)))
addCase("table_exists_nim", fast, proc() = (var v = tableExistsNim(); blackBox(v)))
addCase("table_exists_raw", fast, proc() = (var v = tableExistsRaw(); blackBox(v)))
addCase("profiling_nim", slow, proc() = (var v = profiledNim(); blackBox(v)))
addCase("plain_nim", slow, proc() = (var v = plainNim(); blackBox(v)))
addCase("replacement_scan_nim", fast, proc() = (var v = replacementNim(); blackBox(v)))
addCase("replacement_direct", fast, proc() = (var v = replacementDirect(); blackBox(v)))
addCase("cast_nim", slow, proc() = (var v = castNim(); blackBox(v)))
addCase("cast_builtin", slow, proc() = (var v = castBuiltin(); blackBox(v)))

runCases()
