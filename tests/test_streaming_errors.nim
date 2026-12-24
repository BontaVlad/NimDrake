import std/strutils
import unittest2
import ../src/nimdrake

# The error is raised by a row in the middle of the scan, so the statement
# starts streaming and fails only while chunks are being fetched.
const FailsMidStream = """
  SELECT CASE WHEN i = 500000 THEN error('boom')::BIGINT ELSE i END AS i
  FROM range(1000000) t(i)"""

proc countRows(q: QResult[Streaming]): int =
  for chunk in q:
    result += chunk.len

suite "Streaming: errors while fetching":
  test "iterating raises instead of ending early":
    let con = newDatabase().connect()
    # With several threads DuckDB now and then reports "Interrupted!" from a
    # thread it stopped, instead of the error that made it stop.
    con.execute("SET threads = 1")
    var msg = ""
    try:
      discard con.executeStreaming(con.newStatement(FailsMidStream)).countRows
    except OperationError as e:
      msg = e.msg
    check "boom" in msg

  test "materialize raises instead of returning partial rows":
    let con = newDatabase().connect()
    expect OperationError:
      discard con.executeStreaming(con.newStatement(FailsMidStream)).materialize()

  test "the connection is usable after a failed stream":
    let con = newDatabase().connect()
    expect OperationError:
      discard con.executeStreaming(con.newStatement(FailsMidStream)).countRows
    check con.execute("SELECT 1 AS a").len == 1

  test "a complete stream, an empty one and an early break raise nothing":
    let con = newDatabase().connect()
    check con.executeStreaming(
      con.newStatement("SELECT i FROM range(300000) t(i)")).countRows == 300_000
    check con.executeStreaming(
      con.newStatement("SELECT i FROM range(10) t(i) WHERE i > 99")).countRows == 0
    block:
      for chunk in con.executeStreaming(
          con.newStatement("SELECT i FROM range(300000) t(i)")):
        check chunk.len > 0
        break
    check con.execute("SELECT 1 AS a").len == 1

  test "a second query never silently truncates an open stream":
    # DuckDB 2.x refuses the second query and leaves the stream intact; 1.x runs
    # it and closes the stream. Either way someone gets an error.
    let con = newDatabase().connect()
    let stream = con.executeStreaming(
      con.newStatement("SELECT i FROM range(1000000) t(i)"))
    var refused = false
    try:
      con.execute("SELECT 1")
    except OperationError:
      refused = true
    if refused:
      check stream.countRows == 1_000_000
    else:
      expect OperationError:
        discard stream.countRows
