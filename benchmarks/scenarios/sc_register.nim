## Scenario benchmarks: querying Nim data with SQL. Data: ~300k TPC-H
## lineitems (4 columns) read into a Nim seq at
## startup.
##
## There is no raw C equivalent of registering a Nim seq, so the comparisons
## are against the native DuckDB way of getting the same data queried:
##   register_seq   con.register(seq) (snapshot copy)  vs
##   append_raw     the same rows into a table with the raw C appender
##                  (data chunks, DECIMAL through toDuckDecimal)
##   scan_seq       a grouped aggregate over the registered seq  vs
##   scan_table     the same query over a native table with the same rows
##   scan_qresult   a query over a registered QResult of customer  vs
##   scan_customer  the same query over the customer table
##   scan_source    a custom TableSource producing 1M int64 values  vs
##   scan_range     the same values from DuckDB's range()
import std/[times, strutils]
import ../../src/nimdrake
import ../tpch_data
import ./[harness, rawc]

type
  Lineitem = object
    orderkey {.sqlName: "l_orderkey".}: int64
    quantity {.sqlName: "l_quantity", duckDecimal(15, 2).}: DecimalType
    shipdate {.sqlName: "l_shipdate".}: DateTime
    shipmode {.sqlName: "l_shipmode".}: string

  CountSource = ref object
    total: int

const
  LineitemSql = "SELECT l_orderkey, l_quantity, l_shipdate, l_shipmode " &
    "FROM lineitem WHERE l_orderkey <= 300000"
  # register(seq) names columns after the Nim fields, not sqlName, so the
  # native table uses the same names. A DateTime field registers as TIMESTAMP,
  # the table column is DATE, hence the cast.
  AggSql = "SELECT shipmode, count(*), sum(quantity), max(shipdate)::DATE " &
    "FROM $1 GROUP BY shipmode ORDER BY shipmode"
  CustAggSql = "SELECT c_mktsegment, count(*), sum(c_acctbal) FROM $1 " &
    "GROUP BY c_mktsegment ORDER BY c_mktsegment"
  SourceRows = 1_000_000

echo "DuckDB ", $duckdb_library_version()
let db = newDatabase()
let nimCon = db.connect()
let rawCon = db.connect()
nimCon.loadTpch("0.1")
let rows = nimCon.all(Lineitem, LineitemSql)
doAssert rows.len > 290_000
nimCon.execute("CREATE TABLE li_native AS SELECT l_orderkey AS orderkey, " &
  "l_quantity AS quantity, l_shipdate AS shipdate, l_shipmode AS shipmode " &
  "FROM lineitem WHERE l_orderkey <= 300000")

# --- getting the data in --------------------------------------------------------

proc registerSeqNim() = nimCon.register(rows, name = "li_reg")

var chunkTypes = [
  duckdb_create_logical_type(enum_DUCKDB_TYPE.DUCKDB_TYPE_BIGINT),
  duckdb_create_decimal_type(15, 2),
  duckdb_create_logical_type(enum_DUCKDB_TYPE.DUCKDB_TYPE_DATE),
  duckdb_create_logical_type(enum_DUCKDB_TYPE.DUCKDB_TYPE_VARCHAR)]

proc appendRaw() =
  rawExec(rawCon, "CREATE OR REPLACE TABLE li_append AS FROM li_native LIMIT 0")
  var app: duckdb_appender
  doAssert duckdb_appender_create(rawCon.rawHandle, nil, "li_append",
    addr app) == DuckDBSuccess
  var i = 0
  while i < rows.len:
    let n = min(2048, rows.len - i)
    var chunk = duckdb_create_data_chunk(addr chunkTypes[0], 4)
    let v0 = duckdb_data_chunk_get_vector(chunk, 0)
    let v1 = duckdb_data_chunk_get_vector(chunk, 1)
    let v2 = duckdb_data_chunk_get_vector(chunk, 2)
    let v3 = duckdb_data_chunk_get_vector(chunk, 3)
    let keys = cast[ptr UncheckedArray[int64]](duckdb_vector_get_data(v0))
    let qty = cast[ptr UncheckedArray[int64]](duckdb_vector_get_data(v1))
    let days = cast[ptr UncheckedArray[int32]](duckdb_vector_get_data(v2))
    for r in 0 ..< n:
      let li = addr rows[i + r]
      keys[r] = li.orderkey
      qty[r] = cast[int64](toDuckDecimal(li.quantity, 15, 2).lo)
      days[r] = toDatetime(li.shipdate).days
      duckdb_vector_assign_string_element_len(v3, r.idx_t,
        li.shipmode.cstring, li.shipmode.len.idx_t)
    duckdb_data_chunk_set_size(chunk, n.idx_t)
    doAssert duckdb_append_data_chunk(app, chunk) == DuckDBSuccess
    duckdb_destroy_data_chunk(addr chunk)
    i += n
  doAssert duckdb_appender_close(app) == DuckDBSuccess
  doAssert duckdb_appender_destroy(addr app) == DuckDBSuccess

# --- querying it ------------------------------------------------------------------

proc agg(con: Connection, sql, table: string): string =
  $con.execute(sql.replace("$1", table))

proc scanSeqNim(): string = agg(nimCon, AggSql, "li_reg")
proc scanTable(): string = agg(nimCon, AggSql, "li_native")

# The QResult lives at module level and is registered once. Registering a
# QResult held in a local and querying the name after the local is destroyed
# segfaulted (round 1): the registration does not keep the result alive.
# Finding to investigate; this case times only the query.
let custResult = nimCon.execute("SELECT * FROM customer")
nimCon.register(custResult, name = "cust_reg")
proc scanQResultNim(): string = agg(nimCon, CustAggSql, "cust_reg")
proc scanCustomer(): string = agg(nimCon, CustAggSql, "customer")

proc columns(s: CountSource): seq[Column] =
  @[newColumn("v", newLogicalType(DuckType.BigInt), idx = 0)]
proc cardinality(s: CountSource): Cardinality = knownCardinality(s.total)
proc newFiller(s: CountSource): FillFn =
  var cursor = 0
  let total = s.total
  result = proc(chunk: duckdb_data_chunk): int {.closure, gcsafe.} =
    if cursor >= total: return 0
    let n = min(total - cursor, VECTOR_SIZE)
    var w = initVector[DuckType.BigInt](duckdb_data_chunk_get_vector(chunk, 0), n)
    for r in 0 ..< n: w[r] = int64(cursor + r)
    cursor += n
    n
nimCon.register(CountSource(total: SourceRows), name = "count_src")

proc scanSourceNim(): int64 =
  nimCon.value(int64, "SELECT sum(v)::BIGINT FROM count_src")
proc scanRange(): int64 =
  nimCon.value(int64, "SELECT sum(range)::BIGINT FROM range(" & $SourceRows & ")")

# --- startup checks ----------------------------------------------------------

registerSeqNim(); appendRaw()
doAssert scanSeqNim() == scanTable()
doAssert agg(nimCon, AggSql, "li_append") == scanTable()
doAssert scanQResultNim() == scanCustomer()
doAssert scanSourceNim() == scanRange()
doAssert scanRange() == int64(SourceRows) * (SourceRows - 1) div 2

addCase("register_seq_nim", slow, registerSeqNim)
addCase("append_raw", slow, appendRaw)
addCase("scan_seq_nim", slow, proc() = (var v = scanSeqNim(); blackBox(v)))
addCase("scan_table", slow, proc() = (var v = scanTable(); blackBox(v)))
addCase("scan_qresult_nim", slow, proc() = (var v = scanQResultNim(); blackBox(v)))
addCase("scan_customer", slow, proc() = (var v = scanCustomer(); blackBox(v)))
addCase("scan_source_nim", slow, proc() = (var v = scanSourceNim(); blackBox(v)))
addCase("scan_range", slow, proc() = (var v = scanRange(); blackBox(v)))

runCases()
