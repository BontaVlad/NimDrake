## Regression tests for atomic `appendRows`: duplicate-key failures roll back
## all rows and every overload composes with an open `con.transaction`.
import unittest2
import std/[options, times]
import ../src/nimdrake

type
  Row = object
    k: int64

  StampRow = object
    id: int64
    stamp: DateTime
    tags: seq[int64]

proc rowCount(con: Connection, table: string): int64 =
  con.execute("SELECT count(*)::BIGINT FROM " & table).scalar(DuckType.BigInt)

proc setup(table: string): Connection =
  result = newDatabase().connect()
  result.execute("CREATE TABLE " & table & " (k BIGINT PRIMARY KEY)")

iterator duplicateIterator(): Row {.closure.} =
  for i in 0 ..< 299_999:
    yield Row(k: int64(i))
  yield Row(k: 0'i64)

proc duplicateProducer(emit: proc(row: Row) {.closure.}) =
  for i in 0 ..< 299_999:
    emit(Row(k: int64(i)))
  emit(Row(k: 0'i64))

proc duplicateNimProducer(
    emit: proc(row: seq[NimValue]) {.closure.}
) =
  for i in 0 ..< 299_999:
    emit(@[NimValue(kind: nvInt, intVal: int64(i))])
  emit(@[NimValue(kind: nvInt, intVal: 0'i64)])

iterator twoRows(): Row {.closure.} =
  yield Row(k: 1'i64)
  yield Row(k: 2'i64)

proc twoRowProducer(emit: proc(row: Row) {.closure.}) =
  emit(Row(k: 1'i64))
  emit(Row(k: 2'i64))

proc twoNimProducer(
    emit: proc(row: seq[NimValue]) {.closure.}
) =
  emit(@[NimValue(kind: nvInt, intVal: 1'i64)])
  emit(@[NimValue(kind: nvInt, intVal: 2'i64)])

proc rollBack() =
  raise newException(ValueError, "roll back")

template rolledBack(con: Connection, body: untyped) =
  expect ValueError:
    con.transaction:
      body
      rollBack()

suite "appendRows atomicity":
  test "seq duplicate key in last of 300000 rows leaves zero rows":
    let con = setup("append_seq")
    var rows = newSeq[Row](300_000)
    for i in 0 ..< 299_999:
      rows[i] = Row(k: int64(i))
    rows[299_999] = Row(k: 0'i64)
    expect OperationError:
      con.appendRows("append_seq", rows)
    check con.rowCount("append_seq") == 0
    con.appendRows("append_seq", @[Row(k: 7'i64)])
    check con.rowCount("append_seq") == 1

  test "iterator duplicate key in last of 300000 rows leaves zero rows":
    let con = setup("append_iterator")
    let rows = duplicateIterator
    expect OperationError:
      con.appendRows("append_iterator", rows)
    check con.rowCount("append_iterator") == 0

  test "producer duplicate key in last of 300000 rows leaves zero rows":
    let con = setup("append_producer")
    let produce = duplicateProducer
    expect OperationError:
      con.appendRows("append_producer", produce)
    check con.rowCount("append_producer") == 0

  test "seq[seq] duplicate key in last of 300000 rows leaves zero rows":
    let con = setup("append_chunked")
    var rows = newSeq[seq[int64]](300_000)
    for i in 0 ..< 299_999:
      rows[i] = @[int64(i)]
    rows[299_999] = @[0'i64]
    expect OperationError:
      con.appendRows("append_chunked", rows)
    check con.rowCount("append_chunked") == 0
    con.appendRows("append_chunked", @[@[7'i64]])
    check con.rowCount("append_chunked") == 1

  test "seq[seq[Option]] duplicate key in last of 300000 rows leaves zero rows":
    let con = setup("append_option")
    var rows = newSeq[seq[Option[int64]]](300_000)
    for i in 0 ..< 299_999:
      rows[i] = @[some(int64(i))]
    rows[299_999] = @[some(0'i64)]
    expect OperationError:
      con.appendRows("append_option", rows)
    check con.rowCount("append_option") == 0

  test "seq[seq[NimValue]] duplicate key in last of 300000 rows leaves zero rows":
    let con = setup("append_nimvalue")
    var rows = newSeq[seq[NimValue]](300_000)
    for i in 0 ..< 299_999:
      rows[i] = @[NimValue(kind: nvInt, intVal: int64(i))]
    rows[299_999] = @[NimValue(kind: nvInt, intVal: 0'i64)]
    expect OperationError:
      con.appendRows("append_nimvalue", rows)
    check con.rowCount("append_nimvalue") == 0

  test "NimValue producer duplicate key in last of 300000 rows leaves zero rows":
    let con = setup("append_nimproducer")
    let produce = duplicateNimProducer
    expect OperationError:
      con.appendRows("append_nimproducer", produce)
    check con.rowCount("append_nimproducer") == 0

suite "appendRows inside caller transaction":
  test "every overload works inside con.transaction and rolls back":
    let con = setup("tx_append")

    rolledBack(con):
      con.appendRows("tx_append", @[Row(k: 1'i64)])
      check con.rowCount("tx_append") == 1
    check con.rowCount("tx_append") == 0

    rolledBack(con):
      let rows = twoRows
      con.appendRows("tx_append", rows)
      check con.rowCount("tx_append") == 2
    check con.rowCount("tx_append") == 0

    rolledBack(con):
      let produce = twoRowProducer
      con.appendRows("tx_append", produce)
      check con.rowCount("tx_append") == 2
    check con.rowCount("tx_append") == 0

    rolledBack(con):
      con.appendRows("tx_append", @[@[1'i64], @[2'i64]])
      check con.rowCount("tx_append") == 2
    check con.rowCount("tx_append") == 0

    rolledBack(con):
      con.appendRows("tx_append", @[@[some(1'i64)], @[some(2'i64)]])
      check con.rowCount("tx_append") == 2
    check con.rowCount("tx_append") == 0

    rolledBack(con):
      con.appendRows("tx_append", @[@[NimValue(kind: nvInt, intVal: 1'i64)]])
      check con.rowCount("tx_append") == 1
    check con.rowCount("tx_append") == 0

    rolledBack(con):
      let produce = twoNimProducer
      con.appendRows("tx_append", produce)
      check con.rowCount("tx_append") == 2
    check con.rowCount("tx_append") == 0

    con.transaction:
      con.appendRows("tx_append", @[Row(k: 5'i64)])
    check con.rowCount("tx_append") == 1

  test "small appends that fail leave zero rows":
    let con = setup("append_small")
    expect OperationError:
      con.appendRows("append_small", @[Row(k: 1), Row(k: 2), Row(k: 1)])
    check con.rowCount("append_small") == 0
    expect OperationError:
      con.appendRows("append_small", @[@[1'i64], @[1'i64]])
    check con.rowCount("append_small") == 0

    # The second row fails half-way, after its first column was written.
    con.execute("CREATE TABLE stamps (id BIGINT, stamp TIMESTAMP, tags BIGINT[])")
    let good = StampRow(id: 1, stamp: dateTime(2024, mJan, 1, zone = utc()))
    expect ValueError:
      con.appendRows("stamps", @[good, StampRow(id: 2)])
    check con.rowCount("stamps") == 0
    con.appendRows("stamps", @[good])
    check con.rowCount("stamps") == 1

  test "a failure at the buffer size leaves zero rows":
    let con = setup("append_edge")
    for total in [2047, 2048, 2049]:
      var rows = newSeq[Row](total)
      for i in 0 ..< total - 1:
        rows[i] = Row(k: int64(i))
      expect OperationError:
        con.appendRows("append_edge", rows)
      check con.rowCount("append_edge") == 0
