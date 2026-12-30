## Scenario benchmarks: streaming results and reused prepared statements.
## TPC-H SF0.1 in memory.
##
## Floors use the same C calls as NimDrake:
##   - `stream(T, sql)`: a new prepared statement per call, then
##     `duckdb_execute_prepared_streaming` (src/fetch.nim:187-193);
##   - `executeStreaming(stmt)` / `executeStreaming(stmt, args)`: the given
##     statement, bind, `duckdb_execute_prepared_streaming`
##     (src/query.nim:645-680).
## The floor builds the same Nim values; DECIMAL and DATE use the same codec
## functions (fromDuckDecimal, fromDatetime).
##
## Cases:
##   stream         iterate ~300k lineitems as objects, summing a checksum
##   stream_toseq   prepared once, executeStreaming(stmt).toSeq(Lineitem)
##   prepared_reuse prepared once by hand, executeStreaming(stmt, (k,)) by key
import std/[options, times]
import ../../src/nimdrake
import ../tpch_data
import ./[harness, rawc]

const
  LineitemSql = "SELECT l_orderkey, l_quantity, l_shipdate, l_shipmode " &
    "FROM lineitem WHERE l_orderkey <= 300000"
  LookupSql = "SELECT c_custkey, c_name, c_acctbal FROM customer " &
    "WHERE c_custkey = ?"

type
  Lineitem = object
    orderkey {.sqlName: "l_orderkey".}: int64
    quantity {.sqlName: "l_quantity", duckDecimal(15, 2).}: DecimalType
    shipdate {.sqlName: "l_shipdate".}: DateTime
    shipmode {.sqlName: "l_shipmode".}: string

  CustRow = object
    custkey {.sqlName: "c_custkey".}: int64
    name {.sqlName: "c_name".}: string
    acctbal {.sqlName: "c_acctbal", duckDecimal(15, 2).}: DecimalType

echo "DuckDB ", $duckdb_library_version()
let db = newDatabase()
block:
  let setup = db.connect()
  setup.loadTpch("0.1")
  setup.execute("CREATE UNIQUE INDEX customer_pk ON customer (c_custkey)")

let streamCon = db.connect()
let streamRawCon = db.connect()
let toSeqCon = db.connect()
let toSeqRawCon = db.connect()
let reuseCon = db.connect()
let reuseRawCon = db.connect()

proc checksum(li: Lineitem): int64 {.inline.} =
  li.orderkey + li.shipmode.len.int64 + li.shipdate.monthday.int64

proc readLineitem(cols: array[4, pointer], scale, width: int8,
    r: int): Lineitem {.inline.} =
  Lineitem(
    orderkey: cast[ptr UncheckedArray[int64]](cols[0])[r],
    quantity: fromDuckDecimal(scale, width, cols[1], r),
    shipdate: fromDatetime(cast[ptr UncheckedArray[int32]](cols[2])[r]),
    shipmode: rawString(cols[3], r))

proc eachRawLineitem(res: var duckdb_result, emit: proc(li: Lineitem)) =
  let (scale, width) = decimalSpec(res, 1)
  forChunks(res, chunk, n):
    var cols: array[4, pointer]
    for c in 0 .. 3:
      let (data, valid) = column(chunk, c)
      requireValid(valid, n)
      cols[c] = data
    for r in 0 ..< n:
      emit(readLineitem(cols, scale, width, r))

proc executeStreamingRaw(stmt: duckdb_prepared_statement): duckdb_result =
  checkExecuted(duckdb_execute_prepared_streaming(stmt, addr result), result)
  doAssert duckdb_result_is_streaming(result)

# --- stream --------------------------------------------------------------------

proc streamNim(): int64 =
  for li in streamCon.stream(Lineitem, LineitemSql):
    result += checksum(li)

proc streamRaw(): int64 =
  var stmt = rawPrepare(streamRawCon, LineitemSql)
  var res = executeStreamingRaw(stmt)
  var acc = 0'i64
  eachRawLineitem(res, proc(li: Lineitem) = acc += checksum(li))
  duckdb_destroy_result(addr res)
  duckdb_destroy_prepare(addr stmt)
  acc

# --- stream into a seq -----------------------------------------------------------

let toSeqStmt = toSeqCon.newStatement(LineitemSql)
let toSeqRawStmt = rawPrepare(toSeqRawCon, LineitemSql)

proc streamToSeqNim(): seq[Lineitem] =
  toSeqCon.executeStreaming(toSeqStmt).toSeq(Lineitem)

proc streamToSeqRaw(): seq[Lineitem] =
  var res = executeStreamingRaw(toSeqRawStmt)
  let (scale, width) = decimalSpec(res, 1)
  var dest: seq[Lineitem]
  forChunks(res, chunk, n):
    let base = dest.len
    dest.setLen(base + n)
    for c in 0 .. 3:
      let (data, valid) = column(chunk, c)
      requireValid(valid, n)
      case c
      of 0:
        let xs = cast[ptr UncheckedArray[int64]](data)
        for r in 0 ..< n: dest[base + r].orderkey = xs[r]
      of 1:
        for r in 0 ..< n:
          dest[base + r].quantity = fromDuckDecimal(scale, width, data, r)
      of 2:
        let xs = cast[ptr UncheckedArray[int32]](data)
        for r in 0 ..< n: dest[base + r].shipdate = fromDatetime(xs[r])
      else:
        for r in 0 ..< n: dest[base + r].shipmode = rawString(data, r)
  duckdb_destroy_result(addr res)
  dest

# --- a prepared statement reused by hand --------------------------------------------

let reuseStmt = reuseCon.newStatement(LookupSql)
let reuseRawStmt = rawPrepare(reuseRawCon, LookupSql)

proc reuseNim(k: int64): seq[CustRow] =
  reuseCon.executeStreaming(reuseStmt, (k,)).toSeq(CustRow)

proc reuseRaw(k: int64): seq[CustRow] =
  doAssert duckdb_bind_int64(reuseRawStmt, 1, k) == DuckDBSuccess
  var res = executeStreamingRaw(reuseRawStmt)
  let (scale, width) = decimalSpec(res, 2)
  forChunks(res, chunk, n):
    for r in 0 ..< n:
      let (keys, v0) = column(chunk, 0)
      let (names, v1) = column(chunk, 1)
      let (bals, v2) = column(chunk, 2)
      requireValid(v0, n); requireValid(v1, n); requireValid(v2, n)
      result.add CustRow(custkey: cast[ptr UncheckedArray[int64]](keys)[r],
        name: rawString(names, r),
        acctbal: fromDuckDecimal(scale, width, bals, r))
  duckdb_destroy_result(addr res)

var reuseKey = 0'i64
proc nextKey(): int64 =
  reuseKey = reuseKey mod 15_000 + 1
  reuseKey

# --- startup checks ----------------------------------------------------------

block:
  let expected = streamToSeqRaw()
  doAssert expected.len > 290_000 and streamToSeqNim() == expected
  var sum = 0'i64
  for li in expected: sum += checksum(li)
  doAssert streamNim() == sum and streamRaw() == sum
  for k in [1'i64, 7_500, 15_000]:
    let r = reuseRaw(k)
    doAssert r.len == 1 and r[0].custkey == k and reuseNim(k) == r

addCase("stream_nim", slow, proc() = (var v = streamNim(); blackBox(v)))
addCase("stream_raw", slow, proc() = (var v = streamRaw(); blackBox(v)))
addCase("stream_toseq_nim", slow, proc() = (var v = streamToSeqNim(); blackBox(v)))
addCase("stream_toseq_raw", slow, proc() = (var v = streamToSeqRaw(); blackBox(v)))
addCase("prepared_reuse_nim", fast, proc() = (var v = reuseNim(nextKey()); blackBox(v)))
addCase("prepared_reuse_raw", fast, proc() = (var v = reuseRaw(nextKey()); blackBox(v)))

runCases()
