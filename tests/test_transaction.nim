import unittest2
import ../src/nimdrake

proc count(con: Connection): int64 =
  con.execute("SELECT count(*) FROM t").scalar(DuckType.BigInt)

proc setup(): Connection =
  result = newDatabase().connect()
  result.execute("CREATE TABLE t (i INTEGER)")

proc insertThenReturn(con: Connection): int =
  con.transaction:
    con.execute("INSERT INTO t VALUES (1)")
    return 7

# A proc, because a literal `raise` directly inside `expect` makes the rest of
# unittest2's `expect` body unreachable, which the compiler warns about.
proc insertThenRaise(con: Connection) =
  con.transaction:
    con.execute("INSERT INTO t VALUES (1)")
    raise newException(ValueError, "boom")

suite "transaction":
  test "commits when the block finishes":
    let con = setup()
    con.transaction:
      con.execute("INSERT INTO t VALUES (1)")
    check con.count == 1

  test "rolls back and re-raises when the block ends in raise":
    let con = setup()
    expect ValueError:
      insertThenRaise(con)
    check con.count == 0
    # The connection is back in autocommit mode: a new transaction works.
    con.transaction:
      con.execute("INSERT INTO t VALUES (2)")
    check con.count == 1

  test "commits when the block is left with return":
    let con = setup()
    check insertThenReturn(con) == 7
    check con.count == 1
    con.transaction:
      con.execute("INSERT INTO t VALUES (2)")
    check con.count == 2

  test "commits when the block is left with break":
    let con = setup()
    for i in 1 .. 3:
      con.transaction:
        con.execute("INSERT INTO t VALUES (" & $i & ")")
        if i == 2:
          break
    check con.count == 2
    con.transaction:
      con.execute("INSERT INTO t VALUES (9)")
    check con.count == 3

  test "a failing statement rolls back the whole block":
    let con = setup()
    expect OperationError:
      con.transaction:
        con.execute("INSERT INTO t VALUES (1)")
        con.execute("INSERT INTO missing_table VALUES (1)")
    check con.count == 0

  test "transient always rolls back":
    let con = setup()
    con.transient:
      con.execute("INSERT INTO t VALUES (1)")
      check con.count == 1
    check con.count == 0
