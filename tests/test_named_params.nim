import std/[options, strutils]
import unittest2
import ../src/nimdrake

type
  Filter = object
    minId: int64
    label: string

suite "Named parameter binding":
  test "positional ? binding is unchanged, including named tuples":
    let con = newDatabase().connect()
    let r = con.execute(
      "SELECT CAST(? AS VARCHAR) AS b, CAST(? AS BIGINT) AS a",
      (b: "hello", a: 7'i64))
    # Named tuple fields still bind by position: field order is b then a.
    var chunk = r.chunks[0]
    check chunk.vector(0).bindAs(DuckType.Varchar)[0] == "hello"
    check chunk.vector(1).bindAs(DuckType.BigInt)[0] == 7'i64

    let r2 = con.execute(
      "SELECT CAST(? AS BIGINT) AS a, CAST(? AS VARCHAR) AS b",
      (7'i64, "hello"))
    chunk = r2.chunks[0]
    check chunk.vector(0).bindAs(DuckType.BigInt)[0] == 7'i64
    check chunk.vector(1).bindAs(DuckType.Varchar)[0] == "hello"

  test "positional object fields bind in declaration order":
    let con = newDatabase().connect()
    let r = con.execute(
      "SELECT CAST(? AS BIGINT) AS a, CAST(? AS VARCHAR) AS b",
      Filter(minId: 5, label: "five"))
    let chunk = r.chunks[0]
    check chunk.vector(0).bindAs(DuckType.BigInt)[0] == 5'i64
    check chunk.vector(1).bindAs(DuckType.Varchar)[0] == "five"

  test "numbered $1 placeholders stay positional":
    let con = newDatabase().connect()
    let r = con.execute(
      "SELECT CAST($1 AS VARCHAR) AS b, CAST($2 AS BIGINT) AS a",
      (b: "hello", a: 7'i64))
    let chunk = r.chunks[0]
    check chunk.vector(0).bindAs(DuckType.Varchar)[0] == "hello"
    check chunk.vector(1).bindAs(DuckType.BigInt)[0] == 7'i64

  test "named placeholders bind from a tuple by field name":
    let con = newDatabase().connect()
    let r = con.execute(
      "SELECT CAST($a AS BIGINT) AS a, CAST($b AS VARCHAR) AS b",
      (b: "hello", a: 7'i64))
    let chunk = r.chunks[0]
    check chunk.vector(0).bindAs(DuckType.BigInt)[0] == 7'i64
    check chunk.vector(1).bindAs(DuckType.Varchar)[0] == "hello"

  test "named placeholders bind from an object":
    let con = newDatabase().connect()
    let r = con.execute("""
      SELECT CAST($minId AS BIGINT) AS min_id, $label AS label
    """, Filter(minId: 5, label: "five"))
    let chunk = r.chunks[0]
    check chunk.vector(0).bindAs(DuckType.BigInt)[0] == 5'i64
    check chunk.vector(1).bindAs(DuckType.Varchar)[0] == "five"

  test "named matching falls back to case-insensitive":
    let con = newDatabase().connect()
    let r = con.execute(
      "SELECT CAST($MINID AS BIGINT) AS id, $Label AS label",
      Filter(minId: 5, label: "five"))
    let chunk = r.chunks[0]
    check chunk.vector(0).bindAs(DuckType.BigInt)[0] == 5'i64
    check chunk.vector(1).bindAs(DuckType.Varchar)[0] == "five"

  test "a repeated named placeholder binds the same field":
    let con = newDatabase().connect()
    let r = con.execute("SELECT CAST($a AS BIGINT) + CAST($a AS BIGINT)",
      (a: 21'i64,))
    check r.chunks[0].vector(0).bindAs(DuckType.BigInt)[0] == 42'i64

  test "named parameters accept Option values":
    let con = newDatabase().connect()
    let r = con.execute(
      "SELECT CAST($v AS VARCHAR) IS NULL AS is_null", (v: none(string),))
    check r.chunks[0].vector(0).bindAs(DuckType.Boolean)[0] == true
    let r2 = con.execute(
      "SELECT CAST($v AS VARCHAR) IS NULL AS is_null", (v: some("x"),))
    check r2.chunks[0].vector(0).bindAs(DuckType.Boolean)[0] == false

  test "missing field raises ValueError naming the parameter":
    let con = newDatabase().connect()
    var msg = ""
    try:
      discard con.execute(
        "SELECT CAST($a AS BIGINT) + CAST($b AS BIGINT)", (a: 1'i64,))
    except ValueError as e:
      msg = e.msg
    check "b" in msg
    check "missing" in msg

  test "unused field raises ValueError naming the field":
    let con = newDatabase().connect()
    var msg = ""
    try:
      discard con.execute("SELECT CAST($a AS BIGINT)",
        (a: 1'i64, extra: 2'i64))
    except ValueError as e:
      msg = e.msg
    check "extra" in msg
    check "unused" in msg

  test "executeMaterialized binds named parameters on a prepared statement":
    let con = newDatabase().connect()
    con.execute("CREATE TABLE item (id BIGINT, name VARCHAR)")
    let stmt = con.newStatement("INSERT INTO item VALUES ($id, $name)")
    con.executeMaterialized(stmt, (name: "one", id: 1'i64))
    con.executeMaterialized(stmt, (name: "two", id: 2'i64))
    con.executeMaterialized("INSERT INTO item VALUES ($id, $name)",
      (name: "three", id: 3'i64))
    let names = toSeq(con.execute(
      "SELECT name FROM item ORDER BY id").chunks[0].vector(0)
        .bindAs(DuckType.Varchar))
    check names == @["one", "two", "three"]

  test "executeStreaming binds named parameters on statements and queries":
    let con = newDatabase().connect()
    con.execute("CREATE TABLE item (id BIGINT, name VARCHAR)")
    con.execute("INSERT INTO item VALUES (1, 'one'), (2, 'two'), (3, 'three')")
    let sel = con.newStatement(
      "SELECT id, name FROM item WHERE id >= $minId ORDER BY id")
    var names: seq[string]
    for chunk in con.executeStreaming(sel, (minId: 2'i64,)):
      for name in chunk.vector(1).bindAs(DuckType.Varchar):
        names.add name
    check names == @["two", "three"]

    var ids: seq[int64]
    for chunk in con.executeStreaming(
        "SELECT id FROM item WHERE name = $name ORDER BY id", (name: "one",)):
      for id in chunk.vector(0).bindAs(DuckType.BigInt):
        ids.add id
    check ids == @[1'i64]
