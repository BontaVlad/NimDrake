import unittest2
import ../src/nimdrake

suite "withAppender":
  test "closes and flushes when the body completes":
    let con = newDatabase().connect()
    con.execute("CREATE TABLE log (id BIGINT, message VARCHAR)")
    con.withAppender("log", app):
      for i in 1 .. 3:
        app.append(int64(i))
        app.append("event " & $i)
        app.endRow()
    check con.execute("SELECT count(*) FROM log").scalar(DuckType.BigInt) == 3'i64

  test "closes and re-raises when the body raises, flushing partial rows":
    let con = newDatabase().connect()
    con.execute("CREATE TABLE log (id BIGINT, message VARCHAR)")
    var raised = false
    try:
      con.withAppender("log", app):
        app.append(1'i64)
        app.append("first")
        app.endRow()
        raise newException(ValueError, "boom")
    except ValueError as e:
      raised = true
      check e.msg == "boom"
    check raised
    # The documented choice: close flushes rows appended before the error.
    check con.execute("SELECT count(*) FROM log").scalar(DuckType.BigInt) == 1'i64
    # The appender was closed, so the table accepts new appends.
    con.withAppender("log", app):
      app.append(2'i64)
      app.append("second")
      app.endRow()
    check con.execute("SELECT count(*) FROM log").scalar(DuckType.BigInt) == 2'i64

  test "a close failure does not mask a body error":
    let con = newDatabase().connect()
    con.execute("CREATE TABLE log (id BIGINT, message VARCHAR)")
    # Wrong column count makes endRow fail with OperationError.
    var raised = false
    try:
      con.withAppender("log", app):
        app.append(1'i64)
        app.endRow()
    except OperationError:
      raised = true
    check raised

  test "transactions roll back a failed body":
    let con = newDatabase().connect()
    con.execute("CREATE TABLE log (id BIGINT, message VARCHAR)")
    try:
      con.transaction:
        con.withAppender("log", app):
          app.append(1'i64)
          app.append("stays?")
          app.endRow()
          raise newException(ValueError, "rollback")
    except ValueError:
      discard
    check con.execute("SELECT count(*) FROM log").scalar(DuckType.BigInt) == 0'i64

suite "withConnection":
  test "runs the body with a connection and cleans up":
    let db = newDatabase()
    db.withConnection(con):
      con.execute("CREATE TABLE note (id INTEGER)")
      con.execute("INSERT INTO note VALUES (1)")
    db.withConnection(con):
      check con.execute("SELECT count(*) FROM note").scalar(DuckType.BigInt) ==
        1'i64

  test "propagates body exceptions and leaves the database usable":
    let db = newDatabase()
    var raised = false
    try:
      db.withConnection(con):
        con.execute("CREATE TABLE note (id INTEGER)")
        raise newException(ValueError, "worker failed")
    except ValueError as e:
      raised = true
      check e.msg == "worker failed"
    check raised
    db.withConnection(con):
      check con.execute("SELECT count(*) FROM note").scalar(DuckType.BigInt) ==
        0'i64
