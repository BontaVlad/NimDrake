## Measures `appendRows` with an object of int64, string and float: ns per row
## for 1M rows and microseconds per 1-row call (transaction included).
import std/[monotimes, strformat, times]
import ../src/nimdrake

type Row = object
  id: int64
  name: string
  score: float64

const
  BulkRows = 1_000_000
  SingleRows = 5_000

let con = newDatabase().connect()
con.execute("CREATE TABLE bulk_rows (id BIGINT, name VARCHAR, score DOUBLE)")
con.execute("CREATE TABLE single_rows (id BIGINT, name VARCHAR, score DOUBLE)")

var rows = newSeq[Row](BulkRows)
for i in 0 ..< BulkRows:
  rows[i] = Row(id: int64(i), name: "row_" & $i, score: i.float64 * 0.5)

block:
  let start = getMonoTime()
  con.appendRows("bulk_rows", rows)
  let elapsed = getMonoTime() - start
  let count = con.execute(
    "SELECT count(*)::BIGINT FROM bulk_rows").scalar(DuckType.BigInt)
  doAssert count == BulkRows.int64
  echo fmt"bulk: {elapsed.inNanoseconds.float / BulkRows.float:.2f} ns/row " &
    fmt"({elapsed.inMilliseconds} ms for {BulkRows} rows)"

block:
  let row = Row(id: 1, name: "one", score: 1.5)
  let start = getMonoTime()
  for _ in 0 ..< SingleRows:
    con.appendRows("single_rows", [row])
  let elapsed = getMonoTime() - start
  let count = con.execute(
    "SELECT count(*)::BIGINT FROM single_rows").scalar(DuckType.BigInt)
  doAssert count == SingleRows.int64
  echo fmt"single: {elapsed.inNanoseconds.float / SingleRows.float / 1000.0:.2f} us/append"
