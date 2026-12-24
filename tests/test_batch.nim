import unittest2
import std/strutils
import ../src/nimdrake

type
  Person = object
    id: int
    name: string

suite "batch scripts and executeMany":
  test "executeScript returns every result":
    let con = newDatabase().connect()
    let results = con.executeScript("""
      CREATE TABLE t (id INTEGER, name VARCHAR);
      INSERT INTO t VALUES (1, 'one'), (2, 'two');
      SELECT id FROM t ORDER BY id;
    """)
    check results.len == 3
    check results[1].rowsChanged == 2
    var ids: seq[int32]
    for chunk in results[2]:
      for id in chunk.bindAs(0, DuckType.Integer):
        ids.add id
    check ids == @[1'i32, 2]

  test "statements prepares each statement lazily":
    let con = newDatabase().connect()
    var seen = 0
    for statement in con.statements("""
      CREATE TABLE t (i INTEGER);
      INSERT INTO t VALUES (7);
      SELECT i FROM t;
    """):
      inc seen
      let res = con.executeMaterialized(statement)
      if seen == 3:
        check res.scalar(DuckType.Integer) == 7'i32
    check seen == 3

  test "empty script yields no results":
    let con = newDatabase().connect()
    for sql in ["", "   ", "-- just a comment\n;", "/* block; comment */"]:
      check con.executeScript(sql).len == 0
    var seen = 0
    for _ in con.statements("-- only a comment"):
      inc seen
    check seen == 0

  test "executeScript names the failing statement number":
    let con = newDatabase().connect()
    var message = ""
    try:
      discard con.executeScript("""
        CREATE TABLE t (i INTEGER);
        INSERT INTO missing VALUES (1);
        INSERT INTO t VALUES (2);
      """)
    except OperationError as e:
      message = e.msg
    check message.len > 0
    check message.contains("statement 2")
    check con.execute("SELECT count(*) FROM t").scalar(DuckType.BigInt) == 0

  test "comments and semicolons inside strings":
    let con = newDatabase().connect()
    let results = con.executeScript("""
      CREATE TABLE t (s VARCHAR); -- comment with ; inside
      INSERT INTO t VALUES ('a;b'); /* block ; comment */
      SELECT s FROM t;
    """)
    check results.len == 3
    check results[2].scalar(DuckType.Varchar) == "a;b"

  test "executeMany binds positional and named rows":
    let con = newDatabase().connect()
    con.execute("CREATE TABLE people (id INTEGER, name VARCHAR);")
    let inserted = con.executeMany(
      "INSERT INTO people VALUES (?, ?);", [(1, "a"), (2, "b")])
    check inserted == 2
    let named = con.executeMany(
      "INSERT INTO people VALUES ($id, $name);",
      [Person(id: 3, name: "c"), Person(id: 4, name: "d")])
    check named == 2
    check con.execute("SELECT count(*) FROM people").scalar(DuckType.BigInt) == 4
    check con.executeMany("INSERT INTO people VALUES (?, ?);", newSeq[(int, string)]()) == 0

  test "executeMany rolls back everything on a duplicate key":
    let con = newDatabase().connect()
    con.execute("""
      CREATE TABLE people (id INTEGER PRIMARY KEY, name VARCHAR);
      INSERT INTO people VALUES (1, 'one');
    """)
    expect OperationError:
      discard con.executeMany("INSERT INTO people VALUES (?, ?);",
        [(2, "two"), (3, "three"), (1, "duplicate")])
    check con.execute("SELECT count(*) FROM people").scalar(DuckType.BigInt) == 1

  test "executeMany inside an open transaction":
    let con = newDatabase().connect()
    con.execute("CREATE TABLE people (id INTEGER PRIMARY KEY, name VARCHAR);")
    con.transaction:
      let n = con.executeMany(
        "INSERT INTO people VALUES (?, ?);", [(1, "one"), (2, "two")])
      check n == 2
      check con.execute("SELECT count(*) FROM people").scalar(DuckType.BigInt) == 2
    check con.execute("SELECT count(*) FROM people").scalar(DuckType.BigInt) == 2

    expect OperationError:
      con.transaction:
        discard con.executeMany("INSERT INTO people VALUES (?, ?);",
          [(3, "three"), (4, "four"), (3, "duplicate")])
    check con.execute("SELECT count(*) FROM people").scalar(DuckType.BigInt) == 2

    var raised = false
    try:
      con.transaction:
        discard con.executeMany(
          "INSERT INTO people VALUES (?, ?);", [(5, "five")])
        raise newException(ValueError, "abort")
    except ValueError:
      raised = true
    check raised
    check con.execute("SELECT count(*) FROM people").scalar(DuckType.BigInt) == 2
