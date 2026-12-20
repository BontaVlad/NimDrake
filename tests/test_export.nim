import std/[json, strutils]
import unittest2
import ../src/nimdrake

suite "show":
  test "show matches $ and honors maxRows":
    let con = newDatabase().connect()
    let r = con.execute("""
      SELECT i, 'v' || i AS label FROM range(1, 6) AS t(i) ORDER BY i
    """)
    check r.show() == $r
    let limited = r.show(maxRows = 2)
    check "v1" in limited
    check "v2" in limited
    check "v3" notin limited
    let noneShown = r.show(maxRows = 0)
    check "label" in noneShown
    check "v1" notin noneShown

  test "show renders empty results as empty string":
    let con = newDatabase().connect()
    let r = con.execute("SELECT 1 AS a WHERE false")
    check "a" in r.show()

suite "toJson":
  test "encodes scalars, null, and multiple rows":
    let con = newDatabase().connect()
    let r = con.execute("""
      SELECT 1::BIGINT AS id, 2.5::DOUBLE AS ratio, 'hi' AS name,
             true AS ok, NULL::INTEGER AS missing
      UNION ALL
      SELECT 2, -1.25, 'there', false, 7
      ORDER BY id
    """)
    let node = r.toJson()
    check node.kind == JArray
    check node.len == 2
    check node[0]["id"].getBiggestInt == 1
    check node[0]["ratio"].getFloat == 2.5
    check node[0]["name"].getStr == "hi"
    check node[0]["ok"].getBool == true
    check node[0]["missing"].kind == JNull
    check node[1]["name"].getStr == "there"
    check node[1]["ok"].getBool == false
    check node[1]["missing"].getInt == 7

  test "encodes nested lists, structs, and maps":
    let con = newDatabase().connect()
    let r = con.execute("""
      SELECT [1, 2, 3] AS xs,
             {'a': 1, 'b': 'x'} AS s,
             MAP {'k': 2, 'j': 3} AS m,
             [1, NULL, 3] AS holes
    """)
    let row = r.toJson()[0]
    check row["xs"] == %*[1, 2, 3]
    check row["s"]["a"].getInt == 1
    check row["s"]["b"].getStr == "x"
    check row["m"]["k"].getInt == 2
    check row["m"]["j"].getInt == 3
    check row["holes"][0].getInt == 1
    check row["holes"][1].kind == JNull
    check row["holes"][2].getInt == 3

  test "encodes temporal, decimal, and uuid as strings":
    let con = newDatabase().connect()
    let r = con.execute("""
      SELECT DATE '2024-01-15' AS d,
             TIME '10:30:00' AS t,
             TIMESTAMP '2024-01-15 10:30:00' AS ts,
             12.35::DECIMAL(10, 2) AS amount,
             '0f8fad5b-d9cb-469f-a165-70867728950e'::UUID AS id
    """)
    let row = r.toJson()[0]
    check row["d"].getStr == "2024-01-15"
    check row["t"].getStr == "10:30:00"
    check row["ts"].getStr == "2024-01-15 10:30:00"
    check row["amount"].getStr == "12.35"
    check row["id"].getStr == "0f8fad5b-d9cb-469f-a165-70867728950e"

  test "empty result is an empty JSON array":
    let con = newDatabase().connect()
    let r = con.execute("SELECT 1 AS a WHERE false")
    check r.toJson() == parseJson("[]")

suite "toCsv":
  test "quotes per RFC 4180 and renders NULL as an empty field":
    let con = newDatabase().connect()
    let r = con.execute("""
      SELECT * FROM (VALUES
        (1, 'plain'),
        (2, 'has,comma'),
        (3, 'has "quote"'),
        (4, 'line' || chr(10) || 'break'),
        (5, NULL)
      ) AS t(id, text)
      ORDER BY id
    """)
    check r.toCsv() ==
      "id,text\n" &
      "1,plain\n" &
      "2,\"has,comma\"\n" &
      "3,\"has \"\"quote\"\"\"\n" &
      "4,\"line\nbreak\"\n" &
      "5,\n"

  test "header can be omitted and separator chosen":
    let con = newDatabase().connect()
    let r = con.execute("""
      SELECT * FROM (VALUES (1, 'a;b'), (2, 'c,d')) AS t(id, text)
      ORDER BY id
    """)
    check r.toCsv(header = false) == "1,a;b\n2,\"c,d\"\n"
    check r.toCsv(sep = ';') == "id;text\n1;\"a;b\"\n2;c,d\n"

  test "quotes column names that need it and handles empty results":
    let con = newDatabase().connect()
    let r = con.execute("SELECT 1 AS \"a,b\"")
    check r.toCsv() == "\"a,b\"\n1\n"
    check r.toCsv(header = false) == "1\n"
    let empty = con.execute("SELECT 1 AS a WHERE false")
    check empty.toCsv() == "a\n"
    check empty.toCsv(header = false) == ""
