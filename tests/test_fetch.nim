import std/[options, times, sequtils, strutils]
import unittest2
import nint128
import ../src/nimdrake
import ../src/fetch

type
  User = object
    id: int64
    name: string
    note: Option[string]

  NameFilter = object
    minId: int64
    prefix: string

suite "fetch — all":
  test "all decodes every row into objects":
    let con = newDatabase().connect()
    con.execute("CREATE TABLE user (id BIGINT, name VARCHAR, note VARCHAR)")
    con.execute("""
      INSERT INTO user VALUES (1, 'ada', 'admin'), (2, 'linus', NULL)
    """)
    let users = con.all(User, "SELECT * FROM user ORDER BY id")
    check users.len == 2
    check users[0].id == 1 and users[0].name == "ada"
    check users[0].note == some("admin")
    check users[1].id == 2 and users[1].name == "linus"
    check users[1].note == none(string)

  test "all with positional and named arguments":
    let con = newDatabase().connect()
    con.execute("CREATE TABLE user (id BIGINT, name VARCHAR, note VARCHAR)")
    con.execute("""
      INSERT INTO user VALUES (1, 'ada', 'admin'), (2, 'linus', NULL),
        (3, 'grace', NULL)
    """)
    let positional = con.all(User,
      "SELECT * FROM user WHERE id >= ? ORDER BY id", (2'i64,))
    check positional.len == 2
    check positional[0].name == "linus"

    let named = con.all(User,
      "SELECT * FROM user WHERE id >= $minId AND name LIKE $prefix ORDER BY id",
      NameFilter(minId: 1, prefix: "%a%"))
    check named.mapIt(it.name) == @["ada", "grace"]

suite "fetch — one":
  test "one returns none for zero rows and some for one":
    let con = newDatabase().connect()
    con.execute("CREATE TABLE user (id BIGINT, name VARCHAR, note VARCHAR)")
    con.execute("INSERT INTO user VALUES (1, 'ada', 'admin'), (2, 'linus', NULL)")

    check con.one(User, "SELECT * FROM user WHERE id = 99").isNone
    let found = con.one(User, "SELECT * FROM user WHERE id = $id", (id: 1'i64,))
    check found.isSome
    check found.get.name == "ada"
    check found.get.note == some("admin")

  test "one raises ValueError for more than one row":
    let con = newDatabase().connect()
    con.execute("CREATE TABLE user (id BIGINT, name VARCHAR, note VARCHAR)")
    con.execute("INSERT INTO user VALUES (1, 'ada', 'admin'), (2, 'linus', NULL)")
    var raised = false
    try:
      discard con.one(User, "SELECT * FROM user")
    except ValueError as e:
      raised = true
      check "at most one row" in e.msg
    check raised

suite "fetch — value":
  test "value decodes scalar types":
    let con = newDatabase().connect()
    check con.value(int64, "SELECT 42::BIGINT") == 42'i64
    check con.value(int, "SELECT 7::BIGINT") == 7
    check con.value(int32, "SELECT 7::INTEGER") == 7'i32
    check con.value(float64, "SELECT 1.5::DOUBLE") == 1.5
    check con.value(float32, "SELECT 1.5::FLOAT") == 1.5'f32
    check con.value(string, "SELECT 'hello'::VARCHAR") == "hello"
    check con.value(bool, "SELECT true::BOOLEAN") == true
    check con.value(uint64, "SELECT 5::UBIGINT") == 5'u64
    check con.value(seq[byte], r"SELECT '\xAB\xCD'::BLOB") == @[0xAB'u8, 0xCD'u8]

    let d = con.value(DateTime, "SELECT DATE '2024-01-15'")
    check d.year == 2024
    check ord(d.month) == 1
    check d.monthday == 15

    let ts = con.value(DateTime, "SELECT TIMESTAMP '2024-01-15 10:30:00'")
    check ts.hour == 10
    check ts.minute == 30

    let price = con.value(DecimalType, "SELECT 12.35::DECIMAL(10, 2)")
    check $price == "12.35"

    let id = con.value(Uuid, "SELECT '0f8fad5b-d9cb-469f-a165-70867728950e'::UUID")
    check $id == "0f8fad5b-d9cb-469f-a165-70867728950e"

    let huge = con.value(Int128, "SELECT 123456789012345678901234567890::HUGEINT")
    check $huge == "123456789012345678901234567890"

  test "value accepts arguments positionally and by name":
    let con = newDatabase().connect()
    check con.value(int64, "SELECT CAST(? AS BIGINT) + 1", (41'i64,)) == 42'i64
    check con.value(string,
      "SELECT $name || '!'", (name: "hi",)) == "hi!"

  test "value handles NULL only for Option":
    let con = newDatabase().connect()
    check con.value(Option[string], "SELECT NULL::VARCHAR").isNone
    check con.value(Option[int64], "SELECT 9::BIGINT") == some(9'i64)

    var raised = false
    try:
      discard con.value(string, "SELECT NULL::VARCHAR")
    except ValueError as e:
      raised = true
      check "NULL" in e.msg
    check raised

  test "value requires exactly one row and one column":
    let con = newDatabase().connect()
    for sql in ["SELECT 1 AS a, 2 AS b", "SELECT 1::BIGINT WHERE false",
        "SELECT unnest([1, 2])::BIGINT"]:
      var raised = false
      try:
        discard con.value(int64, sql)
      except ValueError as e:
        raised = true
        check "exactly one" in e.msg
      check raised

  test "value rejects a column of the wrong kind":
    let con = newDatabase().connect()
    expect(ValueError):
      discard con.value(int64, "SELECT 1::INTEGER")
    expect(ValueError):
      discard con.value(int32, "SELECT 1::BIGINT")

suite "fetch — stream":
  test "stream yields objects lazily with positional and named args":
    let con = newDatabase().connect()
    con.execute("CREATE TABLE user (id BIGINT, name VARCHAR, note VARCHAR)")
    con.execute("""
      INSERT INTO user VALUES (1, 'ada', 'admin'), (2, 'linus', NULL),
        (3, 'grace', NULL)
    """)
    var names: seq[string]
    for user in con.stream(User, "SELECT * FROM user ORDER BY id"):
      names.add user.name
    check names == @["ada", "linus", "grace"]

    var filtered: seq[string]
    for user in con.stream(User,
        "SELECT * FROM user WHERE id >= $minId AND name LIKE $prefix ORDER BY id",
        NameFilter(minId: 1, prefix: "%a%")):
      filtered.add user.name
    check filtered == @["ada", "grace"]

    var positional: seq[int64]
    for user in con.stream(User,
        "SELECT * FROM user WHERE id > ? ORDER BY id", (1'i64,)):
      positional.add user.id
    check positional == @[2'i64, 3'i64]

  test "breaking out of stream releases the connection":
    type X = object
      x: int64
    let con = newDatabase().connect()
    con.execute("CREATE TABLE n (x BIGINT)")
    con.execute("INSERT INTO n SELECT range FROM range(100000)")
    var first = -1'i64
    for row in con.stream(X, "SELECT x FROM n ORDER BY x"):
      first = row.x
      break
    check first == 0
    check con.value(int64, "SELECT count(*) FROM n") == 100000
