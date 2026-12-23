## Defects raised inside user callbacks must become DuckDB errors the caller can
## catch as OperationError, without killing the process or the connection.
import std/strutils
import unittest2
import ../src/[ffi, database, query, scalar_functions, aggregate_functions,
              table_functions, types, qresult, exceptions]

# ── Scalar callbacks ────────────────────────────────────────────────────────
proc badIndexScalar(x: int64): int64 =
  var a = [10'i64, 20'i64]
  a[int(x)]

proc badOverflowScalar(x: int64): int64 =
  var v = high(int64)
  v + x

# ── Aggregate callbacks ─────────────────────────────────────────────────────
type BadAgg = object
  s: int64

proc badInit(s: var BadAgg) = s.s = 0
proc badIndexUpdate(s: var BadAgg, v: int64) =
  var a = [1'i64, 2'i64]
  s.s += a[int(v)]
proc badOverflowUpdate(s: var BadAgg, v: int64) =
  var x = high(int64)
  s.s += x + v
proc badCombine(dest: var BadAgg, src: BadAgg) = dest.s += src.s
proc badFinalize(s: BadAgg): int64 = s.s

# ── Table function callbacks ────────────────────────────────────────────────
iterator badIndexTable(n: int): int {.closure.} =
  var a = [1, 2]
  yield a[n]

iterator badOverflowTable(n: int64): int64 {.closure.} =
  var x = high(int64)
  yield x + n

proc expectDefectAndAlive(conn: Connection, sql, defectName: string) =
  var msg = ""
  try:
    discard conn.execute(sql)
  except OperationError as e:
    msg = e.msg
  check msg.contains(defectName)
  var got: int64 = 0
  for chunk in conn.execute("SELECT 42::BIGINT"):
    got = chunk.vector(0).bindAs(DuckType.BigInt)[0]
  check got == 42

test "scalar IndexDefect becomes OperationError":
  let conn = newDatabase().connect()
  conn.registerScalar(badIndexScalar)
  expectDefectAndAlive(conn, "SELECT badIndexScalar(5::BIGINT)", "IndexDefect")

test "scalar OverflowDefect becomes OperationError":
  let conn = newDatabase().connect()
  conn.registerScalar(badOverflowScalar)
  expectDefectAndAlive(conn, "SELECT badOverflowScalar(1::BIGINT)",
    "OverflowDefect")

test "aggregate IndexDefect becomes OperationError":
  let conn = newDatabase().connect()
  conn.registerAggregate("badAggIndex", badInit, badIndexUpdate, badCombine,
    badFinalize)
  expectDefectAndAlive(conn, "SELECT badAggIndex(5::BIGINT)", "IndexDefect")

test "aggregate OverflowDefect becomes OperationError":
  let conn = newDatabase().connect()
  conn.registerAggregate("badAggOverflow", badInit, badOverflowUpdate,
    badCombine, badFinalize)
  expectDefectAndAlive(conn, "SELECT badAggOverflow(1::BIGINT)",
    "OverflowDefect")

test "table function IndexDefect becomes OperationError":
  let conn = newDatabase().connect()
  conn.registerTableFunction(badIndexTable)
  expectDefectAndAlive(conn, "SELECT * FROM badIndexTable(5)", "IndexDefect")

test "table function OverflowDefect becomes OperationError":
  let conn = newDatabase().connect()
  conn.registerTableFunction(badOverflowTable)
  expectDefectAndAlive(conn, "SELECT * FROM badOverflowTable(1::BIGINT)",
    "OverflowDefect")
