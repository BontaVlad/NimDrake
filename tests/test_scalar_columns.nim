import std/strutils
import std/os
import unittest2
import ../src/[database, query, scalar_columns, types, qresult, exceptions,
                ffi]

# ── Column-at-a-time procs ──────────────────────────────────────────────────

proc colTriple(a: Vector[DuckType.BigInt],
               result: var Vector[DuckType.BigInt]) =
  for i in 0 ..< result.len:
    result.rawData[i] = a.rawData[i] * 3

proc colScale(a, b: Vector[DuckType.Double],
              result: var Vector[DuckType.Double]) =
  for i in 0 ..< result.len:
    result.rawData[i] = a.rawData[i] * 2.5 + b.rawData[i]

proc colAppendX(s: Vector[DuckType.Varchar],
                result: var Vector[DuckType.Varchar]) =
  var buf: array[256, char]
  for i in 0 ..< result.len:
    let r = s.borrow(i)
    let ln = r.len
    if ln > 0:
      copyMem(addr buf[0], r.data, ln)
    buf[ln] = 'x'
    result.setString(i, addr buf[0], ln + 1)

proc colPlus(a: Vector[DuckType.BigInt],
             result: var Vector[DuckType.BigInt]) =
  for i in 0 ..< result.len:
    result[i] = a[i] + 100

proc colAddConst(a, b: Vector[DuckType.BigInt],
                 result: var Vector[DuckType.BigInt]) =
  for i in 0 ..< result.len:
    result.rawData[i] = a.rawData[i] + b.rawData[i]

proc colNullAware(a: Vector[DuckType.BigInt],
                  result: var Vector[DuckType.BigInt]) =
  for i in 0 ..< result.len:
    if a.valid(i):
      result[i] = a[i] * 2
    else:
      result[i] = -1

proc colNullAwareSetNull(a: Vector[DuckType.BigInt],
                         result: var Vector[DuckType.BigInt]) =
  for i in 0 ..< result.len:
    if a.valid(i) and a[i] >= 0:
      result[i] = a[i]
    else:
      result.setNull(i)

proc colBadIndex(a: Vector[DuckType.BigInt],
                 result: var Vector[DuckType.BigInt]) =
  let arr = [10'i64, 20'i64]
  for i in 0 ..< result.len:
    result[i] = arr[int(a[i])]

# ── Tests ───────────────────────────────────────────────────────────────────

test "ints via rawData openArray":
  let conn = newDatabase().connect()
  conn.registerScalarColumns("colTriple", colTriple)
  var got: seq[int64]
  for chunk in conn.execute(
      "SELECT colTriple(i::BIGINT) FROM range(10) t(i) ORDER BY i"):
    let v = chunk.vector(0).bindAs(DuckType.BigInt)
    for i in 0 ..< v.len:
      got.add v[i]
  check got == @[0'i64, 3, 6, 9, 12, 15, 18, 21, 24, 27]

test "floats via rawData openArray":
  let conn = newDatabase().connect()
  conn.registerScalarColumns("colScale", colScale)
  var got: seq[float64]
  for chunk in conn.execute(
      "SELECT colScale(i::DOUBLE, 1.25::DOUBLE) FROM range(5) t(i) ORDER BY i"):
    let v = chunk.vector(0).bindAs(DuckType.Double)
    for i in 0 ..< v.len:
      got.add v[i]
  check got == @[1.25, 3.75, 6.25, 8.75, 11.25]

test "text in and out via borrow + setString (inline and external)":
  let conn = newDatabase().connect()
  conn.registerScalarColumns("colAppendX", colAppendX)
  var got: seq[string]
  for chunk in conn.execute("""
      SELECT colAppendX(s) FROM (
        VALUES (1, 'a'::VARCHAR),
               (2, '1234567890123'::VARCHAR),
               (3, ''::VARCHAR),
               (4, 'a much longer string beyond the inline limit'::VARCHAR)
      ) t(id, s) ORDER BY id
  """):
    let v = chunk.vector(0).bindAs(DuckType.Varchar)
    for i in 0 ..< v.len:
      got.add v[i]
  check got == @[
    "ax",
    "1234567890123x",
    "x",
    "a much longer string beyond the inline limitx",
  ]

test "NULLs in some rows propagate to NULL output":
  let conn = newDatabase().connect()
  conn.registerScalarColumns("colPlus", colPlus)
  var got: seq[(bool, int64)]
  for chunk in conn.execute("""
      SELECT colPlus(v) AS r FROM (
        VALUES (1, 1::BIGINT), (2, NULL::BIGINT), (3, 3::BIGINT)
      ) t(id, v) ORDER BY id
  """):
    let v = chunk.vector(0).bindAs(DuckType.BigInt)
    for i in 0 ..< v.len:
      got.add (v.valid(i), if v.valid(i): v[i] else: 0'i64)
  check got == @[(true, 101'i64), (false, 0'i64), (true, 103'i64)]

test "NULLs in all rows produce all-NULL output":
  let conn = newDatabase().connect()
  conn.registerScalarColumns("colPlus", colPlus)
  for chunk in conn.execute(
      "SELECT colPlus(NULL::BIGINT) FROM range(5) t(i)"):
    let v = chunk.vector(0).bindAs(DuckType.BigInt)
    check v.len > 0
    for i in 0 ..< v.len:
      check not v.valid(i)
  for chunk in conn.execute("""
      SELECT colPlus(v) FROM (VALUES (NULL::BIGINT), (NULL::BIGINT)) t(v)
  """):
    let v = chunk.vector(0).bindAs(DuckType.BigInt)
    check not v.valid(0)

test "constant argument f(x, 5)":
  let conn = newDatabase().connect()
  conn.registerScalarColumns("colAddConst", colAddConst)
  var sum = 0'i64
  for chunk in conn.execute(
      "SELECT colAddConst(i::BIGINT, 5::BIGINT) FROM range(100) t(i)"):
    let v = chunk.vector(0).bindAs(DuckType.BigInt)
    for i in 0 ..< v.len:
      check v.valid(i)
      sum += v[i]
  check sum == 5450

test "over 5000 rows across multiple chunks":
  let conn = newDatabase().connect()
  conn.registerScalarColumns("colPlus", colPlus)
  var chunks = 0
  var sum = 0'i64
  for chunk in conn.execute(
      "SELECT colPlus(i::BIGINT) FROM range(10000) t(i)"):
    inc chunks
    let v = chunk.vector(0).bindAs(DuckType.BigInt)
    for i in 0 ..< v.len:
      check v.valid(i)
      sum += v[i]
  check chunks > 1
  check sum == 50_995_000

test "handlesNulls leaves validity to the proc":
  let conn = newDatabase().connect()
  conn.registerScalarColumns("colNullAware", colNullAware,
                             handlesNulls = true)
  var got: seq[(bool, int64)]
  for chunk in conn.execute("""
      SELECT colNullAware(v) FROM (
        VALUES (1, 1::BIGINT), (2, NULL::BIGINT), (3, 3::BIGINT)
      ) t(id, v) ORDER BY id
  """):
    let v = chunk.vector(0).bindAs(DuckType.BigInt)
    for i in 0 ..< v.len:
      got.add (v.valid(i), if v.valid(i): v[i] else: 0'i64)
  check got == @[(true, 2'i64), (true, -1'i64), (true, 6'i64)]

test "handlesNulls can set output NULL itself":
  let conn = newDatabase().connect()
  conn.registerScalarColumns("colNullAwareSetNull", colNullAwareSetNull,
                             handlesNulls = true)
  var got: seq[(bool, int64)]
  for chunk in conn.execute("""
      SELECT colNullAwareSetNull(v) FROM (
        VALUES (1, -1::BIGINT), (2, NULL::BIGINT), (3, 3::BIGINT)
      ) t(id, v) ORDER BY id
  """):
    let v = chunk.vector(0).bindAs(DuckType.BigInt)
    for i in 0 ..< v.len:
      got.add (v.valid(i), if v.valid(i): v[i] else: 0'i64)
  check got == @[(false, 0'i64), (false, 0'i64), (true, 3'i64)]

test "IndexDefect becomes OperationError and connection stays usable":
  let conn = newDatabase().connect()
  conn.registerScalarColumns("colBadIndex", colBadIndex)
  var msg = ""
  try:
    discard conn.execute("SELECT colBadIndex(5::BIGINT)")
  except OperationError as e:
    msg = e.msg
  check msg.contains("IndexDefect")
  var got = 0'i64
  for chunk in conn.execute("SELECT 42::BIGINT"):
    got = chunk.vector(0).bindAs(DuckType.BigInt)[0]
  check got == 42

var threadSums: array[8, int64]

proc threadWorker(args: tuple[db: Database, id: int]) {.thread.} =
  let conn = args.db.connect()
  var sum = 0'i64
  for _ in 0 ..< 4:
    let r = conn.execute(
      "SELECT sum(threadTriple(i::BIGINT))::BIGINT FROM range(5000) t(i)")
    for chunk in r:
      sum += chunk.vector(0).bindAs(DuckType.BigInt)[0]
  threadSums[args.id] = sum

test "use from 8 threads":
  let db = newDatabase()
  let nthreads = 8
  # Once per database: functions live in the catalog, and registering the same
  # name from several connections at once is a write conflict in DuckDB.
  let setup = db.connect()
  setup.registerScalarColumns("threadTriple", colTriple)
  var threads = newSeq[Thread[tuple[db: Database, id: int]]](nthreads)
  for i in 0 ..< nthreads:
    createThread(threads[i], threadWorker, (db, i))
  joinThreads(threads)
  const expectedPerRun = 3'i64 * 4999 * 5000 div 2
  for i in 0 ..< nthreads:
    check threadSums[i] == 4 * expectedPerRun
