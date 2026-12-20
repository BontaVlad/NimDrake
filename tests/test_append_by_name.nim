import unittest2
import std/[options, strutils]
import ../src/nimdrake

type
  Address = object
    city: string
    zip: int32

  PersonRow = object
    id: int64
    name: string

  PartialRow = object
    id: int64
    label: string

  ExtraRow = object
    id: int64
    extra: string

  NestedRow = object
    id: int64
    meta: Address
    nums: seq[int64]

  NamedTupleRow = tuple[first: int64, second: string]

suite "appendRows object columns match by name":

  test "reordered columns match by name":
    let con = newDatabase().connect()
    con.execute("CREATE TABLE people (name VARCHAR, id BIGINT)")
    con.appendRows("people", @[
      PersonRow(id: 1, name: "ann"),
      PersonRow(id: 2, name: "bob"),
    ])
    check con.execute(
      "SELECT id FROM people WHERE name = 'ann'").scalar(DuckType.BigInt) == 1'i64
    check con.execute(
      "SELECT name FROM people WHERE id = 2").scalar(DuckType.Varchar) == "bob"
    check con.execute("SELECT count(*) FROM people").scalar(DuckType.BigInt) == 2'i64

  test "column names match case-insensitively":
    let con = newDatabase().connect()
    con.execute("CREATE TABLE cased (NAME VARCHAR, Id BIGINT)")
    con.appendRows("cased", @[PersonRow(id: 7, name: "case")])
    check con.execute(
      "SELECT Id FROM cased WHERE NAME = 'case'").scalar(DuckType.BigInt) == 7'i64

  test "missing column with DEFAULT receives the default; one without gets NULL":
    let con = newDatabase().connect()
    con.execute("""
      CREATE TABLE defaults_row (id BIGINT, retries INTEGER DEFAULT 7,
                                 label VARCHAR)
    """)
    con.execute("""
      CREATE TABLE null_row (id BIGINT, nothing INTEGER, label VARCHAR)
    """)
    con.appendRows("defaults_row", @[PartialRow(id: 1, label: "a")])
    con.appendRows("null_row", @[PartialRow(id: 2, label: "b")])
    check con.execute(
      "SELECT retries FROM defaults_row WHERE id = 1").scalar(DuckType.Integer) == 7'i32
    check con.execute(
      "SELECT label FROM defaults_row WHERE id = 1").scalar(DuckType.Varchar) == "a"
    check con.execute(
      "SELECT nothing IS NULL FROM null_row WHERE id = 2").scalar(DuckType.Boolean)

  test "extra object field raises before any row is appended":
    let con = newDatabase().connect()
    con.execute("CREATE TABLE extra_rows (id BIGINT)")
    var message = ""
    try:
      con.appendRows("extra_rows", @[
        ExtraRow(id: 1, extra: "x"),
        ExtraRow(id: 2, extra: "y"),
      ])
    except ValueError as e:
      message = e.msg
    check "extra" in message
    check "extra_rows" in message
    check con.execute(
      "SELECT count(*) FROM extra_rows").scalar(DuckType.BigInt) == 0'i64

  test "identity order still works via createTable round trip":
    let con = newDatabase().connect()
    con.createTable("people_rt", PersonRow)
    let input = @[PersonRow(id: 10, name: "zoe"), PersonRow(id: 11, name: "max")]
    con.appendRows("people_rt", input)
    let decoded = con.execute("SELECT * FROM people_rt ORDER BY id").toSeq(PersonRow)
    check decoded == input

  test "tuples remain positional regardless of names":
    let con = newDatabase().connect()
    con.execute("CREATE TABLE tuple_rows (x BIGINT, y VARCHAR)")
    con.appendRows("tuple_rows", @[
      (1'i64, "one"),
      (2'i64, "two"),
    ])
    let named: seq[NamedTupleRow] = @[(3'i64, "three")]
    con.appendRows("tuple_rows", named)
    check con.execute(
      "SELECT y FROM tuple_rows WHERE x = 1").scalar(DuckType.Varchar) == "one"
    check con.execute(
      "SELECT y FROM tuple_rows WHERE x = 3").scalar(DuckType.Varchar) == "three"

  test "iterator overload matches reordered columns by name":
    let con = newDatabase().connect()
    con.execute("CREATE TABLE iter_people (name VARCHAR, id BIGINT)")
    iterator generated(): PersonRow {.closure.} =
      for i in 1 .. 3:
        yield PersonRow(id: int64(i), name: "iter" & $i)
    con.appendRows("iter_people", generated)
    check con.execute("SELECT count(*) FROM iter_people").scalar(DuckType.BigInt) == 3'i64
    check con.execute(
      "SELECT id FROM iter_people WHERE name = 'iter2'").scalar(DuckType.BigInt) == 2'i64

  test "callback overload matches reordered columns by name":
    let con = newDatabase().connect()
    con.execute("CREATE TABLE cb_people (name VARCHAR, id BIGINT)")
    con.appendRows("cb_people",
      proc(emit: proc(row: PersonRow) {.closure.}) {.closure.} =
        for i in 1 .. 2:
          emit(PersonRow(id: int64(i), name: "cb" & $i)))
    check con.execute(
      "SELECT id FROM cb_people WHERE name = 'cb2'").scalar(DuckType.BigInt) == 2'i64

  test "iterator and callback validate extra fields before producing rows":
    let con = newDatabase().connect()
    con.execute("CREATE TABLE early_rows (id BIGINT)")
    var iterStarted = false
    var cbStarted = false
    var iterMessage = ""
    var cbMessage = ""
    try:
      let produced = proc(): seq[ExtraRow] = @[]
      iterator generated(): ExtraRow {.closure.} =
        iterStarted = true
        for row in produced():
          yield row
      con.appendRows("early_rows", generated)
    except ValueError as e:
      iterMessage = e.msg
    try:
      con.appendRows("early_rows",
        proc(emit: proc(row: ExtraRow) {.closure.}) {.closure.} =
          cbStarted = true
          emit(ExtraRow(id: 1, extra: "x")))
    except ValueError as e:
      cbMessage = e.msg
    check "extra" in iterMessage
    check "extra" in cbMessage
    check not iterStarted
    check not cbStarted
    check con.execute(
      "SELECT count(*) FROM early_rows").scalar(DuckType.BigInt) == 0'i64

  test "reordered columns use the column's logical type for nested fields":
    let con = newDatabase().connect()
    con.execute("""
      CREATE TABLE nested_by_name (
        nums INTEGER[],
        id BIGINT,
        meta STRUCT(city VARCHAR, zip INTEGER)
      )
    """)
    con.appendRows("nested_by_name", @[
      NestedRow(id: 5, meta: Address(city: "Paris", zip: 75001'i32),
        nums: @[1'i64, 2, 3])
    ])
    check con.execute(
      "SELECT id FROM nested_by_name").scalar(DuckType.BigInt) == 5'i64
    check con.execute(
      "SELECT nums[2] FROM nested_by_name").scalar(DuckType.Integer) == 2'i32
    check con.execute(
      "SELECT typeof(nums) FROM nested_by_name").scalar(DuckType.Varchar) == "INTEGER[]"
    check con.execute(
      "SELECT meta.city FROM nested_by_name").scalar(DuckType.Varchar) == "Paris"
    check con.execute(
      "SELECT meta.zip FROM nested_by_name").scalar(DuckType.Integer) == 75001'i32

  test "sqlName fields match SQL-created columns in another order":
    type
      RenamedRow = object
        id: int64
        fullName {.sqlName: "full_name".}: string
    let con = newDatabase().connect()
    con.execute("CREATE TABLE renamed_rows (full_name VARCHAR, id BIGINT)")
    con.appendRows("renamed_rows", @[
      RenamedRow(id: 1, fullName: "ann"),
      RenamedRow(id: 2, fullName: "bob"),
    ])
    check con.execute(
      "SELECT id FROM renamed_rows WHERE full_name = 'ann'").scalar(
        DuckType.BigInt) == 1'i64
    check con.execute(
      "SELECT full_name FROM renamed_rows WHERE id = 2").scalar(
        DuckType.Varchar) == "bob"
    check con.execute("SELECT count(*) FROM renamed_rows").scalar(
      DuckType.BigInt) == 2'i64

  test "sqlName createTable, appendRows and toSeq round trip":
    type
      RenamedRow = object
        id: int64
        fullName {.sqlName: "full_name".}: string
    let con = newDatabase().connect()
    con.createTable("renamed_rt", RenamedRow)
    let input = @[
      RenamedRow(id: 10, fullName: "zoe"),
      RenamedRow(id: 11, fullName: "max"),
    ]
    con.appendRows("renamed_rt", input)
    check con.execute(
      "SELECT full_name FROM renamed_rt WHERE id = 10").scalar(
        DuckType.Varchar) == "zoe"
    let decoded = con.execute(
      "SELECT * FROM renamed_rt ORDER BY id").toSeq(RenamedRow)
    check decoded == input
