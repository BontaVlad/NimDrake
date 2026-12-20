import std/options
import unittest2
import ../src/[database, query, types, qresult, complex, aggregate_functions]

# Two state types with the same conventional callback names in one module:
# overload resolution must pick the overload matching the state type.

type
  AvgState = object
    total: float64
    count: int64

  MaxState = object
    value: int64
    seen: bool

proc init(s: var AvgState) =
  s.total = 0
  s.count = 0

proc update(s: var AvgState, val: int64) =
  s.total += val.float64
  inc s.count

proc combine(dest: var AvgState, src: AvgState) =
  dest.total += src.total
  dest.count += src.count

proc finalize(s: AvgState): float64 =
  if s.count == 0: 0.0 else: s.total / s.count.float64

proc init(s: var MaxState) =
  s.value = low(int64)
  s.seen = false

proc update(s: var MaxState, val: int64) =
  if not s.seen or val > s.value:
    s.value = val
    s.seen = true

proc combine(dest: var MaxState, src: MaxState) =
  if src.seen and (not dest.seen or src.value > dest.value):
    dest = src

proc finalize(s: MaxState): Option[int64] =
  if s.seen: some(s.value) else: none(int64)

test "aggregate from state type — average":
  let con = newDatabase().connect()
  con.registerAggregate("my_avg", AvgState)
  check con.execute(
    "SELECT my_avg(i) FROM range(1, 5) t(i)").scalar(DuckType.Double) == 2.5
  check con.execute(
    "SELECT my_avg(i) FROM range(0) t(i)").scalar(DuckType.Double) == 0.0

test "aggregate from state type — second state type in same module":
  let con = newDatabase().connect()
  con.registerAggregate("my_max", MaxState)
  check con.execute(
    "SELECT my_max(i) FROM range(0, 8) t(i)").scalar(DuckType.BigInt) == 7

test "aggregate from state type — GROUP BY and NULL-on-empty":
  let con = newDatabase().connect()
  con.registerAggregate("my_max", MaxState)
  var rows: seq[(int32, int64)] = @[]
  for chunk in con.execute("""
    SELECT (i % 2)::INTEGER AS g, my_max(i) AS m
    FROM range(0, 8) t(i)
    GROUP BY g
    ORDER BY g
  """):
    let g = chunk.bindAs(0, DuckType.Integer)
    let m = chunk.bindAs(1, DuckType.BigInt)
    for i in 0 ..< chunk.len:
      rows.add((g[i], m[i]))
  check rows == @[(0'i32, 6'i64), (1'i32, 7'i64)]

  check con.execute(
    "SELECT my_max(i) IS NULL FROM range(0) t(i)"
  ).scalar(DuckType.Boolean) == true

test "both state-type aggregates are available on one connection":
  let con = newDatabase().connect()
  con.registerAggregate("my_avg", AvgState)
  con.registerAggregate("my_max", MaxState)
  var gotMax = 0'i64
  var gotAvg = 0.0
  for chunk in con.execute(
      "SELECT my_avg(i) AS a, my_max(i) AS m FROM range(1, 5) t(i)"):
    gotAvg = chunk.bindAs(0, DuckType.Double)[0]
    gotMax = chunk.bindAs(1, DuckType.BigInt)[0]
  check gotAvg == 2.5
  check gotMax == 4

# Explicit four-proc form remains available alongside the state-type form.
type NamedSum = object
  total: int64

proc namedInit(s: var NamedSum) = s.total = 0
proc namedUpdate(s: var NamedSum, v: int64) = s.total += v
proc namedCombine(dst: var NamedSum, src: NamedSum) = dst.total += src.total
proc namedFinalize(s: NamedSum): int64 = s.total

test "explicit registerAggregate(con, name, 4 procs) is unchanged":
  let con = newDatabase().connect()
  con.registerAggregate("named_sum", namedInit, namedUpdate, namedCombine,
    namedFinalize)
  check con.execute(
    "SELECT named_sum(i) FROM range(1, 11) t(i)").scalar(DuckType.BigInt) == 55
