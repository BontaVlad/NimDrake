import std/[options, strutils, tables, times]
import unittest2
import ../src/[nimdrake, seq_source]

type
  Color = enum
    red, green, blue

  Person = object
    id: int64
    name: string
    age: Option[int32]
    score: Option[float64]
    color: Color
    created: DateTime
    amount {.duckDecimal(10, 2).}: DecimalType
    uid: Uuid
    payload: seq[byte]

  BigRow = object
    id: int64
    bucket: int32
    label: string

proc samplePeople(): seq[Person] =
  @[
    Person(
      id: 1, name: "Ada", age: some(36'i32), score: some(1.5), color: red,
      created: dateTime(2020, mJan, 15, 10, 30, 0, zone = utc()),
      amount: newDecimal("12.50"),
      uid: initUuid("00000000-0000-0000-0000-000000000001"),
      payload: @[byte 1, 2, 3],
    ),
    Person(
      id: 2, name: "Bob", age: none(int32), score: none(float64), color: blue,
      created: dateTime(2021, mFeb, 1, zone = utc()),
      amount: newDecimal("3.25"),
      uid: initUuid("00000000-0000-0000-0000-000000000002"),
      payload: @[],
    ),
    Person(
      id: 3, name: "Grace", age: some(45'i32), score: some(2.25), color: green,
      created: dateTime(2022, mMar, 3, 12, 0, 0, zone = utc()),
      amount: newDecimal("100.00"),
      uid: initUuid("00000000-0000-0000-0000-000000000003"),
      payload: @[byte 9],
    ),
  ]

test "register(seq) — deduced name, filter, join, aggregate":
  let con = newDatabase().connect()
  let people = samplePeople()
  con.register(people)

  let filtered = con.execute("""
    SELECT name FROM people WHERE id >= 2 ORDER BY id
  """)
  var names: seq[string] = @[]
  for chunk in filtered:
    names.add chunk.bindAs(0, DuckType.Varchar).toSeq
  check names == @["Bob", "Grace"]

  con.register(people, name = "p")
  con.execute("CREATE TABLE team (member_id BIGINT, team_name VARCHAR)")
  con.execute("INSERT INTO team VALUES (1, 'math'), (3, 'navy')")
  var joined: seq[(string, string)] = @[]
  for chunk in con.execute("""
    SELECT p.name, t.team_name
    FROM p JOIN team t ON p.id = t.member_id
    ORDER BY p.id
  """):
    let n = chunk.bindAs(0, DuckType.Varchar)
    let tn = chunk.bindAs(1, DuckType.Varchar)
    for i in 0 ..< chunk.len:
      joined.add((n[i], tn[i]))
  check joined == @[("Ada", "math"), ("Grace", "navy")]

  let agg = con.execute(
    "SELECT count(*), sum(id)::BIGINT FROM people WHERE color = 'red' OR age IS NULL")
  var count = 0'i64
  var total = 0'i64
  for chunk in agg:
    count = chunk.bindAs(0, DuckType.BigInt)[0]
    total = chunk.bindAs(1, DuckType.BigInt)[0]
  check count == 2
  check total == 3

test "register(seq) — Option fields become NULL":
  let con = newDatabase().connect()
  con.register(samplePeople(), name = "people")
  let r = con.execute(
    "SELECT age IS NULL, score IS NULL FROM people WHERE id = 2")
  var ageNull = false
  var scoreNull = false
  for chunk in r:
    ageNull = chunk.bindAs(0, DuckType.Boolean)[0]
    scoreNull = chunk.bindAs(1, DuckType.Boolean)[0]
  check ageNull
  check scoreNull

  # Read back through the struct mapper: NULL -> none, enum/date/uuid/decimal.
  let rows = con.execute(
    "SELECT * FROM people WHERE id = 1").toSeq(Person)
  check rows.len == 1
  check rows[0].id == 1
  check rows[0].name == "Ada"
  check rows[0].age == some(36'i32)
  check rows[0].score == some(1.5)
  check rows[0].color == red
  check rows[0].created == dateTime(2020, mJan, 15, 10, 30, 0, zone = utc())
  check rows[0].uid == initUuid("00000000-0000-0000-0000-000000000001")
  check rows[0].payload == @[byte 1, 2, 3]

  let bob = con.execute("SELECT * FROM people WHERE id = 2").toSeq(Person)
  check bob[0].age.isNone
  check bob[0].score.isNone
  check bob[0].color == blue
  check bob[0].payload.len == 0

test "register(seq) — column types and duckDecimal pragma":
  let con = newDatabase().connect()
  con.register(samplePeople(), name = "people")
  var types: seq[(string, string)] = @[]
  for chunk in con.execute("DESCRIBE people"):
    let names = chunk.bindAs(0, DuckType.Varchar)
    let kinds = chunk.bindAs(1, DuckType.Varchar)
    for i in 0 ..< chunk.len:
      types.add((names[i], kinds[i]))
  var got = initTable[string, string]()
  for (n, k) in types:
    got[n] = k
  check got["id"] == "BIGINT"
  check got["name"] == "VARCHAR"
  check got["age"] == "INTEGER"
  check got["score"] == "DOUBLE"
  check got["amount"] == "DECIMAL(10,2)"
  check got["created"] == "TIMESTAMP"
  check got["uid"] == "UUID"
  check got["payload"] == "BLOB"
  check got["color"].startsWith("ENUM(")

  let dec = con.execute(
    "SELECT amount::VARCHAR FROM people WHERE id = 1").scalar(DuckType.Varchar)
  check dec == "12.50"

test "register(seq) — empty seq":
  let con = newDatabase().connect()
  let empty: seq[Person] = @[]
  con.register(empty, name = "empty_people")
  check con.execute(
    "SELECT count(*) FROM empty_people").scalar(DuckType.BigInt) == 0
  var rows: seq[Person]
  for chunk in con.execute("SELECT * FROM empty_people"):
    rows.add chunk.toSeq(Person)
  check rows.len == 0

test "register(seq) — two scans of the same view":
  let con = newDatabase().connect()
  con.register(samplePeople(), name = "people")

  # Self-join runs two independent scans with independent cursors.
  var pairs: seq[(int64, int64)] = @[]
  for chunk in con.execute("""
    SELECT a.id, b.id FROM people a JOIN people b ON a.id < b.id ORDER BY a.id, b.id
  """):
    let a = chunk.bindAs(0, DuckType.BigInt)
    let b = chunk.bindAs(1, DuckType.BigInt)
    for i in 0 ..< chunk.len:
      pairs.add((a[i], b[i]))
  check pairs == @[(1'i64, 2'i64), (1'i64, 3'i64), (2'i64, 3'i64)]

  # A second scan after the first has finished still starts at row 0.
  let first = con.execute("SELECT id FROM people ORDER BY id").scalar(DuckType.BigInt)
  let second = con.execute("SELECT id FROM people ORDER BY id DESC").scalar(DuckType.BigInt)
  check first == 1
  check second == 3

test "register(seq) — large seq spans multiple chunks (> 2048 rows)":
  let con = newDatabase().connect()
  var data = newSeq[BigRow](5000)
  for i in 0 ..< data.len:
    data[i] = BigRow(id: int64(i), bucket: int32(i mod 4), label: "row" & $i)
  con.register(data, name = "big")

  check con.execute("SELECT count(*) FROM big").scalar(DuckType.BigInt) == 5000
  check con.execute(
    "SELECT sum(id)::BIGINT FROM big").scalar(DuckType.BigInt) ==
    4999'i64 * 5000'i64 div 2
  check con.execute(
    "SELECT count(*) FROM big WHERE bucket = 2"
  ).scalar(DuckType.BigInt) == 1250

  let decoded = con.execute(
    "SELECT * FROM big WHERE id >= 4997 ORDER BY id").toSeq(BigRow)
  check decoded.len == 3
  check decoded[0].id == 4997
  check decoded[0].label == "row4997"
  check decoded[2].id == 4999

test "register(seq) — snapshot copy; register again refreshes":
  let con = newDatabase().connect()
  var people = samplePeople()
  con.register(people, name = "people")

  people.add(Person(id: 4, name: "Linus", age: none(int32),
    score: none(float64), color: red,
    created: dateTime(2023, mJan, 1, zone = utc()),
    amount: newDecimal("1.00"),
    uid: initUuid("00000000-0000-0000-0000-000000000004"), payload: @[]))
  people[0].name = "Changed"

  check con.execute(
    "SELECT count(*) FROM people").scalar(DuckType.BigInt) == 3
  check con.execute(
    "SELECT name FROM people WHERE id = 1").scalar(DuckType.Varchar) == "Ada"

  con.register(people, name = "people")
  check con.execute(
    "SELECT count(*) FROM people").scalar(DuckType.BigInt) == 4
  check con.execute(
    "SELECT name FROM people WHERE id = 1").scalar(DuckType.Varchar) == "Changed"

test "register(seq) — projection pushdown fills only requested columns":
  let con = newDatabase().connect()
  con.register(samplePeople(), name = "people")

  var rows: seq[(string, int64)] = @[]
  for chunk in con.execute("SELECT name, id FROM people ORDER BY id"):
    let names = chunk.bindAs(0, DuckType.Varchar)
    let ids = chunk.bindAs(1, DuckType.BigInt)
    for i in 0 ..< chunk.len:
      rows.add((names[i], ids[i]))
  check rows == @[("Ada", 1'i64), ("Bob", 2'i64), ("Grace", 3'i64)]

  check con.execute(
    "SELECT color::VARCHAR FROM people WHERE id = 3").scalar(DuckType.Varchar) == "green"

test "register(seq) — UTF-8 validation: invalid becomes NULL, short and long":
  type StrRow = object
    id: int64
    s: string
  let con = newDatabase().connect()
  let goodShort = "caf\u00e9"                 # valid non-ASCII, 5 bytes
  let goodLong = "unicode \u00e9 " & "abcdefghijkl" # valid, > 12 bytes
  let badShort = "a\xffb"                     # invalid byte, <= 12 bytes
  let badLong = "abcdefghijklmnop\xff"        # invalid byte, > 12 bytes
  let rows = @[
    StrRow(id: 1, s: goodShort),
    StrRow(id: 2, s: goodLong),
    StrRow(id: 3, s: badShort),
    StrRow(id: 4, s: badLong),
    StrRow(id: 5, s: ""),
  ]
  con.register(rows, name = "strs")
  check con.execute(
    "SELECT count(*) FROM strs WHERE s IS NULL").scalar(DuckType.BigInt) == 2
  check con.execute(
    "SELECT s FROM strs WHERE id = 1").scalar(DuckType.Varchar) == goodShort
  check con.execute(
    "SELECT s FROM strs WHERE id = 2").scalar(DuckType.Varchar) == goodLong
  check con.execute(
    "SELECT s IS NULL FROM strs WHERE id = 5").scalar(DuckType.Boolean) == false
  check con.execute(
    "SELECT s FROM strs WHERE id = 5").scalar(DuckType.Varchar) == ""

test "register(seq) — UTF-8 check sees every byte, lengths 0..20":
  # The ASCII fast path uses overlapping word loads for short strings and
  # tails; an invalid byte at any position of any length must still be found.
  type StrRow = object
    id: int64
    s: string
  let con = newDatabase().connect()
  var rows: seq[StrRow]
  var expectNull = 0
  var id = 0'i64
  for length in 0 .. 20:
    rows.add StrRow(id: id, s: 'a'.repeat(length)); inc id      # pure ASCII
    for pos in 0 ..< length:
      var bad = 'a'.repeat(length)
      bad[pos] = '\xff'                                         # invalid byte
      rows.add StrRow(id: id, s: bad); inc id; inc expectNull
      if length >= 2 and pos + 1 < length:
        var good = 'a'.repeat(length)
        good[pos] = '\xc3'; good[pos + 1] = '\xa9'               # valid "é"
        rows.add StrRow(id: id, s: good); inc id
  con.register(rows, name = "utf8_grid")
  check con.execute("SELECT count(*) FROM utf8_grid WHERE s IS NULL").scalar(
    DuckType.BigInt) == expectNull
  var nimNonNull = 0
  for r in rows:
    if '\xff' notin r.s: inc nimNonNull
  check con.execute("SELECT count(*) FROM utf8_grid WHERE s IS NOT NULL").scalar(
    DuckType.BigInt) == nimNonNull

proc acceptsTableSource[S: TableSource](s: S) =
  discard s.columns
  discard s.cardinality
  discard s.newFiller

test "toSeqSource satisfies TableSource and is scannable":
  let con = newDatabase().connect()
  let source = toSeqSource(samplePeople())
  acceptsTableSource(source)
  con.register(source, name = "src_people")
  check con.execute(
    "SELECT count(*) FROM src_people").scalar(DuckType.BigInt) == 3
