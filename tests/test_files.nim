import std/[os, strutils]
import unittest2
import ../src/nimdrake
import ../src/files

proc tempPath(name: string): string =
  result = getTempDir() / ("nimdrake_test_" & name)
  if fileExists(result):
    removeFile(result)

suite "File helpers":
  test "readCsv reads with header and without":
    let con = newDatabase().connect()
    let path = tempPath("read.csv")
    writeFile(path, "id,name\n1,alice\n2,bob\n")
    try:
      let withHeader = con.readCsv(path)
      check withHeader.columnName(0) == "id"
      check withHeader.columnName(1) == "name"
      let names = toSeq(withHeader.chunks[0].vector(1)
        .bindAs(DuckType.Varchar))
      check names == @["alice", "bob"]

      let noHeader = con.readCsv(path, header = false)
      check noHeader.rlen == 3
      check noHeader.columnName(0) == "column0"
      let ids = toSeq(noHeader.chunks[0].vector(0).bindAs(DuckType.Varchar))
      check ids == @["id", "1", "2"]
    finally:
      removeFile(path)

  test "readCsv binds paths containing quotes":
    let con = newDatabase().connect()
    let path = tempPath("quo'te.csv")
    writeFile(path, "id\n7\n")
    try:
      let r = con.readCsv(path)
      check r.chunks[0].vector(0).bindAs(DuckType.BigInt)[0] == 7'i64
    finally:
      removeFile(path)

  test "copyTo parquet and readParquet round-trip":
    let con = newDatabase().connect()
    con.execute("CREATE TABLE item (id BIGINT, name VARCHAR)")
    con.execute("INSERT INTO item VALUES (1, 'one'), (2, NULL), (3, 'three')")
    let path = tempPath("items.parquet")
    try:
      con.copyTo("SELECT * FROM item ORDER BY id;", path)
      check fileExists(path)
      let r = con.readParquet(path)
      check r.columnCount == 2
      check toSeq(r.chunks[0].vector(0).bindAs(DuckType.BigInt)) ==
        @[1'i64, 2'i64, 3'i64]
      let names = r.chunks[0].vector(1).bindAs(DuckType.Varchar)
      check not names.valid(1)
      check names[0] == "one"
      check names[2] == "three"
    finally:
      removeFile(path)

  test "copyTo csv writes a header and round-trips through readCsv":
    let con = newDatabase().connect()
    con.execute("CREATE TABLE item (id BIGINT, name VARCHAR)")
    con.execute("INSERT INTO item VALUES (1, 'a,b'), (2, NULL)")
    let path = tempPath("items.csv")
    try:
      con.copyTo("SELECT * FROM item ORDER BY id", path, cfCsv)
      let text = readFile(path)
      check text == "id,name\n1,\"a,b\"\n2,\n"
      let r = con.readCsv(path)
      check r.rlen == 2
      let names = toSeq(r.chunks[0].vector(1).bindAs(DuckType.Varchar))
      check names[0] == "a,b"
    finally:
      removeFile(path)

  test "copyTo json and readJson":
    let con = newDatabase().connect()
    con.execute("CREATE TABLE item (id BIGINT, name VARCHAR)")
    con.execute("INSERT INTO item VALUES (1, 'one'), (2, 'two')")
    let path = tempPath("items.json")
    try:
      con.copyTo("SELECT * FROM item ORDER BY id", path, cfJson)
      let text = readFile(path).strip()
      check text.splitLines().len == 2
      check "\"id\":1" in text

      let r = con.readJson(path)
      check r.rlen == 2
      check r.columnName(0) == "id"
      let names = toSeq(r.chunks[0].vector(1).bindAs(DuckType.Varchar))
      check names == @["one", "two"]
    finally:
      removeFile(path)

  test "copyTo binds paths containing quotes":
    let con = newDatabase().connect()
    con.execute("CREATE TABLE item (id BIGINT)")
    con.execute("INSERT INTO item VALUES (42)")
    let path = tempPath("quo'te.parquet")
    try:
      con.copyTo("SELECT * FROM item", path)
      check fileExists(path)
      let r = con.readParquet(path)
      check r.chunks[0].vector(0).bindAs(DuckType.BigInt)[0] == 42'i64
    finally:
      removeFile(path)
