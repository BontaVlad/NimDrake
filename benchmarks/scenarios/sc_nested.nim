## Scenario benchmarks: nested types and zero-copy access. TPC-H SF0.1 in
## memory.
##
## Nested: one row per customer with orders (~10k rows): a LIST of
## DOUBLE (~15 per row), a STRUCT of two BIGINTs and a MAP(BIGINT, VARCHAR),
## decoded into `seq[float64]`, an object and a `Table`. The floor decodes the
## same vectors with the raw C API (list entries + child vector, struct
## children, map = list of struct(key, value)) into the same Nim values.
## Both run `duckdb_query` (no arguments).
##
## Zero-copy: ~300k lineitems, sum of l_orderkey and of the
## l_comment lengths, through NimDrake's `bindAs` / `borrow` (no Nim string
## is built) and through raw vector pointers.
import std/tables
import ../../src/nimdrake
import ../tpch_data
import ./[harness, rawc]

type
  Info = object
    orders: int64
    last: int64

  NestedRow = object
    custkey: int64
    prices: seq[float64]
    info: Info
    status: tables.Table[int64, string]

const
  NestedTableSql = """
    CREATE TABLE nested AS SELECT
      o_custkey AS custkey,
      list(o_totalprice::DOUBLE ORDER BY o_orderkey) AS prices,
      {'orders': count(*)::BIGINT, 'last': max(o_orderkey)::BIGINT} AS info,
      map(list(o_orderkey ORDER BY o_orderkey),
          list(o_orderstatus ORDER BY o_orderkey)) AS status
    FROM orders GROUP BY o_custkey ORDER BY o_custkey"""
  NestedSql = "SELECT * FROM nested"
  ZeroCopySql = "SELECT l_orderkey, l_comment FROM lineitem " &
    "WHERE l_orderkey <= 300000"

echo "DuckDB ", $duckdb_library_version()
let db = newDatabase()
block:
  let setup = db.connect()
  setup.loadTpch("0.1")
  setup.execute(NestedTableSql)
let nimCon = db.connect()
let rawCon = db.connect()

# --- nested ------------------------------------------------------------------

proc nestedNim(): seq[NestedRow] = nimCon.all(NestedRow, NestedSql)

proc nestedRaw(): seq[NestedRow] =
  var res = rawQuery(rawCon, NestedSql)
  forChunks(res, chunk, n):
    let base = result.len
    result.setLen(base + n)
    var vecs: array[4, duckdb_vector]
    for c in 0 .. 3:
      vecs[c] = duckdb_data_chunk_get_vector(chunk, c.idx_t)
      requireValid(cast[Validity](duckdb_vector_get_validity(vecs[c])), n)
    let keys = cast[ptr UncheckedArray[int64]](duckdb_vector_get_data(vecs[0]))
    let priceEntries = cast[ptr UncheckedArray[duckdb_list_entry]](
      duckdb_vector_get_data(vecs[1]))
    let prices = cast[ptr UncheckedArray[float64]](duckdb_vector_get_data(
      duckdb_list_vector_get_child(vecs[1])))
    let orders = cast[ptr UncheckedArray[int64]](duckdb_vector_get_data(
      duckdb_struct_vector_get_child(vecs[2], 0)))
    let last = cast[ptr UncheckedArray[int64]](duckdb_vector_get_data(
      duckdb_struct_vector_get_child(vecs[2], 1)))
    let mapEntries = cast[ptr UncheckedArray[duckdb_list_entry]](
      duckdb_vector_get_data(vecs[3]))
    let mapStruct = duckdb_list_vector_get_child(vecs[3])
    let mapKeys = cast[ptr UncheckedArray[int64]](duckdb_vector_get_data(
      duckdb_struct_vector_get_child(mapStruct, 0)))
    let mapValues = duckdb_vector_get_data(
      duckdb_struct_vector_get_child(mapStruct, 1))
    for r in 0 ..< n:
      let row = addr result[base + r]
      row.custkey = keys[r]
      let pe = priceEntries[r]
      row.prices = newSeq[float64](pe.length.int)
      if pe.length > 0:
        copyMem(addr row.prices[0], addr prices[pe.offset.int],
          pe.length.int * sizeof(float64))
      row.info = Info(orders: orders[r], last: last[r])
      let me = mapEntries[r]
      row.status = initTable[int64, string](me.length.int)
      for j in me.offset.int ..< int(me.offset + me.length):
        row.status[mapKeys[j]] = rawString(mapValues, j)
  duckdb_destroy_result(addr res)

# --- zero-copy ---------------------------------------------------------------

proc zeroCopyNim(): (int64, int64) =
  for chunk in nimCon.execute(ZeroCopySql):
    let keys = chunk.vector(0).bindAs(DuckType.BigInt)
    let comments = chunk.vector(1).bindAs(DuckType.Varchar)
    for i in 0 ..< keys.len:
      result[0] += keys[i]
      result[1] += comments.borrow(i).len.int64

proc zeroCopyRaw(): (int64, int64) =
  var res = rawQuery(rawCon, ZeroCopySql)
  forChunks(res, chunk, n):
    let (keyData, v0) = column(chunk, 0)
    let (strData, v1) = column(chunk, 1)
    requireValid(v0, n); requireValid(v1, n)
    let keys = cast[ptr UncheckedArray[int64]](keyData)
    let strs = cast[ptr UncheckedArray[duckdb_string_t]](strData)
    for i in 0 ..< n:
      result[0] += keys[i]
      result[1] += int64(cast[ptr uint32](addr strs[i])[])
  duckdb_destroy_result(addr res)

# --- startup checks ----------------------------------------------------------

block:
  let a = nestedRaw()
  doAssert a.len > 9_000 and nestedNim() == a
  var elements = 0
  for row in a:
    doAssert row.prices.len.int64 == row.info.orders and
      row.status.len.int64 == row.info.orders
    elements += row.prices.len
  doAssert elements == 150_000
  let z = zeroCopyRaw()
  doAssert z[0] > 0 and z[1] > 0 and zeroCopyNim() == z

addCase("nested_nim", slow, proc() = (var v = nestedNim(); blackBox(v)))
addCase("nested_raw", slow, proc() = (var v = nestedRaw(); blackBox(v)))
addCase("zerocopy_nim", slow, proc() = (var v = zeroCopyNim(); blackBox(v)))
addCase("zerocopy_raw", slow, proc() = (var v = zeroCopyRaw(); blackBox(v)))

runCases()
