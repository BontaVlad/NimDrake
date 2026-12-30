## Scenario benchmarks: user-defined functions. Data: ~300k TPC-H lineitems
## copied into table `li`.
##
## Scalar: x * 3 over l_orderkey, summed.
##   scalar_row_nim      registerScalar(proc(x: int64): int64)
##   scalar_columns_nim  registerScalarColumns, a loop over rawData
##   scalar_raw          raw C scalar function (cdecl callback over the
##                       vectors, duckdb_register_scalar_function): floor
##   scalar_builtin      `l_orderkey * 3` in SQL
## Table function: 0 ..< 1M from a Nim closure iterator, summed.
##   table_fn_nim        registerTableFunction(iterator)
##   table_fn_range      DuckDB range(): native comparison
## Aggregate: sum of l_orderkey, total and per l_shipmode.
##   agg_nim / agg_group_nim          registerAggregate(init, update, ...)
##   agg_builtin / agg_group_builtin  sum(): native comparison
import ../../src/nimdrake
import ../tpch_data
import ./harness

const TableFnRows = 1_000_000

echo "DuckDB ", $duckdb_library_version()
let db = newDatabase()
let con = db.connect()
con.loadTpch("0.1")
con.execute("CREATE TABLE li AS SELECT l_orderkey, l_shipmode FROM lineitem " &
  "WHERE l_orderkey <= 300000")

# --- scalar --------------------------------------------------------------------

proc triple(x: int64): int64 = x * 3
con.registerScalar(triple)

proc colTriple(a: Vector[DuckType.BigInt], result: var Vector[DuckType.BigInt]) =
  for i in 0 ..< result.len:
    result.rawData[i] = a.rawData[i] * 3
con.registerScalarColumns("col_triple", colTriple)

proc rawTriple(info: duckdb_function_info, input: duckdb_data_chunk,
    output: duckdb_vector) {.cdecl.} =
  let n = int(duckdb_data_chunk_get_size(input))
  let src = cast[ptr UncheckedArray[int64]](duckdb_vector_get_data(
    duckdb_data_chunk_get_vector(input, 0)))
  let dst = cast[ptr UncheckedArray[int64]](duckdb_vector_get_data(output))
  for i in 0 ..< n: dst[i] = src[i] * 3

block:
  var f = duckdb_create_scalar_function()
  var bigint = duckdb_create_logical_type(enum_DUCKDB_TYPE.DUCKDB_TYPE_BIGINT)
  duckdb_scalar_function_set_name(f, "raw_triple")
  duckdb_scalar_function_add_parameter(f, bigint)
  duckdb_scalar_function_set_return_type(f, bigint)
  duckdb_scalar_function_set_function(f, rawTriple)
  doAssert duckdb_register_scalar_function(con.rawHandle, f) == DuckDBSuccess
  duckdb_destroy_scalar_function(addr f)
  duckdb_destroy_logical_type(addr bigint)

proc sumOf(expr: string): int64 =
  con.value(int64, "SELECT sum(" & expr & ")::BIGINT FROM li")

proc scalarRowNim(): int64 = sumOf("triple(l_orderkey)")
proc scalarColumnsNim(): int64 = sumOf("col_triple(l_orderkey)")
proc scalarRaw(): int64 = sumOf("raw_triple(l_orderkey)")
proc scalarBuiltin(): int64 = sumOf("l_orderkey * 3")

# --- table function ----------------------------------------------------------------

iterator countTo(n: int): int {.closure.} =
  for i in 0 ..< n:
    yield i
con.registerTableFunction(countTo)

proc tableFnNim(): int64 =
  con.value(int64, "SELECT sum(c)::BIGINT FROM countTo(" & $TableFnRows & ") t(c)")
proc tableFnRange(): int64 =
  con.value(int64, "SELECT sum(c)::BIGINT FROM range(" & $TableFnRows & ") t(c)")

# --- aggregate ---------------------------------------------------------------------

type SumState = object
  s: int64
proc sinit(s: var SumState) = s.s = 0
proc supd(s: var SumState, v: int64) = s.s += v
proc scomb(dest: var SumState, src: SumState) = dest.s += src.s
proc sfin(s: SumState): int64 = s.s
con.registerAggregate("nim_sum", sinit, supd, scomb, sfin)

proc aggNim(): int64 = con.value(int64, "SELECT nim_sum(l_orderkey) FROM li")
proc aggBuiltin(): int64 = sumOf("l_orderkey")
proc aggGroupNim(): string =
  $con.execute("SELECT l_shipmode, nim_sum(l_orderkey) FROM li " &
    "GROUP BY l_shipmode ORDER BY l_shipmode")
proc aggGroupBuiltin(): string =
  $con.execute("SELECT l_shipmode, sum(l_orderkey)::BIGINT FROM li " &
    "GROUP BY l_shipmode ORDER BY l_shipmode")

# --- startup checks ----------------------------------------------------------

block:
  let expected = scalarBuiltin()
  doAssert expected > 0 and scalarRowNim() == expected and
    scalarColumnsNim() == expected and scalarRaw() == expected
  doAssert tableFnNim() == tableFnRange()
  doAssert tableFnRange() == int64(TableFnRows) * (TableFnRows - 1) div 2
  doAssert aggNim() == aggBuiltin()
  doAssert aggGroupNim().len > 0
  # Same numbers per group: compare the sums only (column names differ).
  doAssert con.value(int64, "SELECT sum(x)::BIGINT FROM (SELECT nim_sum(l_orderkey) " &
    "AS x FROM li GROUP BY l_shipmode)") == aggBuiltin()

addCase("scalar_row_nim", slow, proc() = (var v = scalarRowNim(); blackBox(v)))
addCase("scalar_columns_nim", slow, proc() = (var v = scalarColumnsNim(); blackBox(v)))
addCase("scalar_raw", slow, proc() = (var v = scalarRaw(); blackBox(v)))
addCase("scalar_builtin", slow, proc() = (var v = scalarBuiltin(); blackBox(v)))
addCase("table_fn_nim", slow, proc() = (var v = tableFnNim(); blackBox(v)))
addCase("table_fn_range", slow, proc() = (var v = tableFnRange(); blackBox(v)))
addCase("agg_nim", slow, proc() = (var v = aggNim(); blackBox(v)))
addCase("agg_builtin", slow, proc() = (var v = aggBuiltin(); blackBox(v)))
addCase("agg_group_nim", slow, proc() = (var v = aggGroupNim(); blackBox(v)))
addCase("agg_group_builtin", slow, proc() = (var v = aggGroupBuiltin(); blackBox(v)))

runCases()
