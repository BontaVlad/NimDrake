## FetchStats (-d:nimdrakeStats, set for this file by test_fetch_stats.nims).
import std/[strutils, times]
import unittest2
import ../src/nimdrake

type Row = object
  id: int64
  name: string

suite "fetchStats":
  setup:
    let con = newDatabase().connect()
    con.execute("CREATE TABLE t AS SELECT range AS id, 'n' || range AS name FROM range(10000)")
    resetFetchStats()

  test "is enabled for this test":
    check statsEnabled

  test "typed fetch counts execute, fetch and decode":
    let rows = con.all(Row, "SELECT id, name FROM t")
    check rows.len == 10000
    let s = fetchStats()
    check s.executes == 1
    check s.prepares == 0          # no arguments: run directly
    check s.chunks >= 5            # 10000 rows / 2048 per chunk
    check s.rowsFetched == 10000
    check s.rowsDecoded == 10000
    check s.executeTime > DurationZero
    check s.decodeTime > DurationZero

  test "parameterized queries count one prepare, then cache hits":
    con.statementCacheSize = 8
    for i in 0 ..< 3:
      check con.value(int64, "SELECT count(*) FROM t WHERE id < ?", (100'i64,)) == 100
    let s = fetchStats()
    check s.prepares == 1
    check s.executes == 3
    check s.prepareTime > DurationZero

  test "streaming iterators count decoded rows":
    var n = 0
    for row in con.stream(Row, "SELECT id, name FROM t"):
      inc n
    check n == 10000
    let s = fetchStats()
    check s.rowsDecoded == 10000
    check s.rowsFetched == 10000

  test "resetFetchStats zeroes the counters":
    discard con.all(Row, "SELECT id, name FROM t LIMIT 10")
    resetFetchStats()
    let s = fetchStats()
    check s.executes == 0 and s.chunks == 0 and s.rowsDecoded == 0
    check s.decodeTime == DurationZero
    check ($s).contains("decode")
