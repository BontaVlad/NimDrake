## Times a registered 5M-row Nim seq at 1 and 8 DuckDB threads.
## Build and run: nim c -r -d:release benchmarks/bench_parallel_scan.nim
import std/[monotimes, strformat, times]
import ../src/nimdrake

const
  Rows = 5_000_000
  Runs = 5

type
  Row = object
    id: int64
    label: string

proc makeRows(n: int): seq[Row] =
  result = newSeq[Row](n)
  for i in 0 ..< n:
    result[i] = Row(id: int64(i), label: "row" & $i)

proc timed(con: Connection, sql: string, expected: int64): float =
  ## Warms up, then returns the fastest of `Runs` executions in milliseconds.
  doAssert con.execute(sql).scalar(DuckType.BigInt) == expected, sql
  result = Inf
  for _ in 0 ..< Runs:
    let start = getMonoTime()
    let got = con.execute(sql).scalar(DuckType.BigInt)
    let ms = inMicroseconds(getMonoTime() - start).float / 1000.0
    doAssert got == expected
    if ms < result: result = ms

proc report(con: Connection, name, sql: string, expected: int64) =
  var best: array[1..8, float]
  for threads in [1, 8]:
    con.execute("SET threads = " & $threads)
    best[threads] = con.timed(sql, expected)
  let speedup = best[1] / best[8]
  echo &"{name}: 1 thread {best[1]:.2f} ms, 8 threads {best[8]:.2f} ms, " &
    &"{speedup:.2f}x"

var rows = makeRows(Rows)
var sumId = 0'i64
var sumLabelLen = 0'i64
for row in rows:
  sumId += row.id
  sumLabelLen += row.label.len
let source = toSeqSource(rows)
rows.setLen(0)

let con = newDatabase().connect()
con.register(source, name = "big")
con.report("integer aggregate (sum id)",
  "SELECT sum(id)::BIGINT FROM big", sumId)
con.report("string aggregate (sum label length)",
  "SELECT sum(length(label))::BIGINT FROM big", sumLabelLen)
