## Scenario benchmarks: writing Nim data into tables. Data: the 15k TPC-H
## customers, read into Nim at startup.
##
## Floors, raw DuckDB C API producing the same table contents:
##   append_chunk_raw   appender + `duckdb_append_data_chunk`, 2048 rows per
##                      chunk; DECIMAL through the same `toDuckDecimal`
##                      (src/codec.nim:466). Floor for the `appendRows` forms.
##   appender_rows_raw  appender + one `duckdb_append_*` per value and
##                      `end_row`; DECIMAL as text, as NimDrake's
##                      `append(DecimalType)` does (src/query.nim:395-402).
##                      Floor for the manual appender.
##   create_table_raw   `duckdb_query` of the DDL that `createTable` emits
##                      (read back from duckdb_tables() at startup).
## Every append body first recreates its empty table with the same
## `CREATE OR REPLACE TABLE ... LIMIT 0` on both sides, so the timed work
## includes that reset (a few hundred us).
##
## Cases:
##   append_seq       appendRows(seq[Customer])
##   append_iter      appendRows(iterator)
##   append_callback  appendRows(callback)
##   appender_manual  withAppender + append per value + endRow
##   create_table     createTable(Customer, orReplace = true)
import std/strutils
import ../../src/nimdrake
import ../tpch_data
import ./harness

type
  Customer = object
    custkey {.sqlName: "c_custkey".}: int64
    name {.sqlName: "c_name".}: string
    address {.sqlName: "c_address".}: string
    nationkey {.sqlName: "c_nationkey".}: int32
    phone {.sqlName: "c_phone".}: string
    acctbal {.sqlName: "c_acctbal", duckDecimal(15, 2).}: DecimalType
    mktsegment {.sqlName: "c_mktsegment".}: string
    comment {.sqlName: "c_comment".}: string

echo "DuckDB ", $duckdb_library_version()
let db = newDatabase()
let nimCon = db.connect()
let rawCon = db.connect()
nimCon.loadTpch("0.1")
let customers = nimCon.all(Customer, "SELECT * FROM customer ORDER BY c_custkey")
doAssert customers.len == 15_000

proc rawQuery(sql: string) =
  var res: duckdb_result
  doAssert duckdb_query(rawCon.rawHandle, sql.cstring, addr res) ==
    DuckDBSuccess, sql
  duckdb_destroy_result(addr res)

proc reset(tbl: string) =
  rawQuery("CREATE OR REPLACE TABLE " & tbl &
    " AS SELECT * FROM customer LIMIT 0")

proc tableMatches(tbl: string): bool =
  nimCon.all(Customer, "SELECT * FROM " & tbl & " ORDER BY c_custkey") ==
    customers

# --- NimDrake ---------------------------------------------------------------

proc appendSeqNim() =
  reset("t_seq")
  nimCon.appendRows("t_seq", customers)

proc appendIterNim() =
  reset("t_iter")
  let rows = iterator(): Customer =
    for c in customers: yield c
  nimCon.appendRows("t_iter", rows)

proc appendCallbackNim() =
  reset("t_cb")
  nimCon.appendRows("t_cb", proc(emit: proc(row: Customer) {.closure.}) =
    for c in customers: emit(c))

proc appenderManualNim() =
  reset("t_manual")
  nimCon.withAppender("t_manual", app):
    for c in customers:
      app.append(c.custkey)
      app.append(c.name)
      app.append(c.address)
      app.append(c.nationkey)
      app.append(c.phone)
      app.append(c.acctbal)
      app.append(c.mktsegment)
      app.append(c.comment)
      app.endRow()

# --- raw C floors ------------------------------------------------------------

proc logical(t: duckdb_type): duckdb_logical_type = duckdb_create_logical_type(t)
var chunkTypes = [
  logical(enum_DUCKDB_TYPE.DUCKDB_TYPE_BIGINT),
  logical(enum_DUCKDB_TYPE.DUCKDB_TYPE_VARCHAR),
  logical(enum_DUCKDB_TYPE.DUCKDB_TYPE_VARCHAR),
  logical(enum_DUCKDB_TYPE.DUCKDB_TYPE_INTEGER),
  logical(enum_DUCKDB_TYPE.DUCKDB_TYPE_VARCHAR),
  duckdb_create_decimal_type(15, 2),
  logical(enum_DUCKDB_TYPE.DUCKDB_TYPE_VARCHAR),
  logical(enum_DUCKDB_TYPE.DUCKDB_TYPE_VARCHAR)]

proc newRawAppender(tbl: string): duckdb_appender =
  doAssert duckdb_appender_create(rawCon.rawHandle, nil, tbl.cstring,
    addr result) == DuckDBSuccess

proc closeRawAppender(app: var duckdb_appender) =
  doAssert duckdb_appender_close(app) == DuckDBSuccess
  doAssert duckdb_appender_destroy(addr app) == DuckDBSuccess

proc setString(vec: duckdb_vector, r: int, s: string) {.inline.} =
  duckdb_vector_assign_string_element_len(vec, r.idx_t, s.cstring, s.len.idx_t)

proc appendChunkRaw() =
  reset("t_chunk")
  var app = newRawAppender("t_chunk")
  var i = 0
  while i < customers.len:
    let n = min(2048, customers.len - i)
    var chunk = duckdb_create_data_chunk(addr chunkTypes[0], chunkTypes.len.idx_t)
    var vecs: array[8, duckdb_vector]
    for c in 0 .. 7: vecs[c] = duckdb_data_chunk_get_vector(chunk, c.idx_t)
    let keys = cast[ptr UncheckedArray[int64]](duckdb_vector_get_data(vecs[0]))
    let nations = cast[ptr UncheckedArray[int32]](duckdb_vector_get_data(vecs[3]))
    let balances = cast[ptr UncheckedArray[int64]](duckdb_vector_get_data(vecs[5]))
    for r in 0 ..< n:
      let c = addr customers[i + r]
      keys[r] = c.custkey
      setString(vecs[1], r, c.name)
      setString(vecs[2], r, c.address)
      nations[r] = c.nationkey
      setString(vecs[4], r, c.phone)
      balances[r] = cast[int64](toDuckDecimal(c.acctbal, 15, 2).lo)
      setString(vecs[6], r, c.mktsegment)
      setString(vecs[7], r, c.comment)
    duckdb_data_chunk_set_size(chunk, n.idx_t)
    doAssert duckdb_append_data_chunk(app, chunk) == DuckDBSuccess
    duckdb_destroy_data_chunk(addr chunk)
    i += n
  closeRawAppender(app)

proc appendStr(app: duckdb_appender, s: string) {.inline.} =
  doAssert duckdb_append_varchar_length(app, s.cstring, s.len.idx_t) ==
    DuckDBSuccess

proc appenderRowsRaw() =
  reset("t_rows")
  var app = newRawAppender("t_rows")
  for c in customers:
    doAssert duckdb_append_int64(app, c.custkey) == DuckDBSuccess
    appendStr(app, c.name)
    appendStr(app, c.address)
    doAssert duckdb_append_int32(app, c.nationkey) == DuckDBSuccess
    appendStr(app, c.phone)
    appendStr(app, $c.acctbal)
    appendStr(app, c.mktsegment)
    appendStr(app, c.comment)
    doAssert duckdb_appender_end_row(app) == DuckDBSuccess
  closeRawAppender(app)

# --- createTable -----------------------------------------------------------------

nimCon.createTable("t_ddl", Customer, orReplace = true)
let ddl = nimCon.value(string,
  "SELECT sql FROM duckdb_tables() WHERE table_name = 't_ddl'")
doAssert ddl.startsWith("CREATE TABLE t_ddl")
let rawDdl = ddl.replace("CREATE TABLE t_ddl", "CREATE OR REPLACE TABLE t_ddl_raw")
echo "createTable DDL: ", ddl

proc createTableNim() = nimCon.createTable("t_ddl", Customer, orReplace = true)
proc createTableRaw() = rawQuery(rawDdl)

# --- startup checks ----------------------------------------------------------

appendSeqNim(); appendIterNim(); appendCallbackNim(); appenderManualNim()
appendChunkRaw(); appenderRowsRaw()
for t in ["t_seq", "t_iter", "t_cb", "t_manual", "t_chunk", "t_rows"]:
  doAssert tableMatches(t), t
createTableRaw()

addCase("append_seq_nim", slow, appendSeqNim)
addCase("append_iter_nim", slow, appendIterNim)
addCase("append_callback_nim", slow, appendCallbackNim)
addCase("append_chunk_raw", slow, appendChunkRaw)
addCase("appender_manual_nim", slow, appenderManualNim)
addCase("appender_rows_raw", slow, appenderRowsRaw)
addCase("create_table_nim", fast, createTableNim)
addCase("create_table_raw", fast, createTableRaw)

runCases()
