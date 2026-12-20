import unittest2
import std/options
import std/tables as tbl
import ../src/nimdrake

type
  User = object
    homeAddress: string
    age: int64

  UserOpt = object
    homeAddress: string
    age: Option[int64]
    nickname: Option[string]

  Mood = enum
    calm
    excited

  MoodRow = object
    mood: Mood

  UuidRow = object
    id: Uuid

  ListRow = object
    xs: seq[int32]

  Address = object
    city: string
    zip: int32

  AddressRow = object
    id: int64
    address: Address

  DecimalRow = object
    id: int64
    price: DecimalType

suite "Test struct_mapping — seq[Object] via ToSeq":

  test "Simple Users via ToSeq from materialized result":
    let db = newDatabase()
    let con = db.connect()
    con.execute("CREATE TABLE users (homeAddress VARCHAR, age BIGINT)")
    con.appendRows("users", @[
      User(homeAddress: "NYC", age: 30),
      User(homeAddress: "LA", age: 25),
    ])
    let res = con.execute("SELECT homeAddress, age FROM users ORDER BY age")
    let users = res.toSeq(User)
    check users.len == 2
    check users[0].homeAddress == "LA"
    check users[0].age == 25
    check users[1].homeAddress == "NYC"
    check users[1].age == 30
    # Ensure typed access is int64
    check users[0].age is int64

  test "CreateType creates persistent duckdb type":
    let db = newDatabase()
    let con = db.connect()
    let lt = con.createType(User, "users_t", orReplace = true)
    check lt != nil
    # Check duckdb_types contains it
    let dt = con.execute("SELECT 1 FROM duckdb_types() WHERE type_name = 'users_t'")
    var found = false
    for ch in dt:
      if ch.len > 0: found = true
    check found

  test "ToSeq handles nullable Option fields":
    let db = newDatabase()
    let con = db.connect()
    con.execute("CREATE TABLE users_opt (homeAddress VARCHAR, age BIGINT, nickname VARCHAR)")
    # Insert via SQL for NULL handling
    con.execute("INSERT INTO users_opt VALUES ('NYC', 30, NULL)")
    con.execute("INSERT INTO users_opt VALUES ('LA', NULL, 'lala')")
    let res = con.execute("SELECT homeAddress, age, nickname FROM users_opt ORDER BY homeAddress")
    let rows = res.toSeq(UserOpt)
    check rows.len == 2
    # Ordered by homeAddress: LA, NYC
    check rows[0].homeAddress == "LA"
    check rows[0].age.isNone  # actually age NULL for LA? Wait LA has NULL age? Let's see inserts: first NYC 30 NULL, second LA NULL lala
    # Correction: row 0 = LA with NULL age, some nickname
    check rows[0].nickname == some("lala")
    check rows[1].homeAddress == "NYC"
    check rows[1].age == some(30'i64)
    check rows[1].nickname.isNone

  test "ToSeq case-insensitive column matching":
    let db = newDatabase()
    let con = db.connect()
    con.execute("CREATE TABLE users2 (HOMEADDRESS VARCHAR, AGE BIGINT)")
    con.execute("INSERT INTO users2 VALUES ('Boston', 40)")
    let res = con.execute("SELECT HOMEADDRESS, AGE FROM users2")
    let users = res.toSeq(User)
    check users.len == 1
    check users[0].homeAddress == "Boston"
    check users[0].age == 40

  test "ToSeq ignores extra columns":
    let db = newDatabase()
    let con = db.connect()
    con.execute("CREATE TABLE users3 (homeAddress VARCHAR, age BIGINT, extra VARCHAR)")
    con.execute("INSERT INTO users3 VALUES ('X', 1, 'ignored')")
    let res = con.execute("SELECT homeAddress, age, extra FROM users3")
    let users = res.toSeq(User)
    check users.len == 1
    check users[0].homeAddress == "X"

  test "ToSeq raises on missing non-optional column":
    let db = newDatabase()
    let con = db.connect()
    con.execute("CREATE TABLE users4 (homeAddress VARCHAR)")
    con.execute("INSERT INTO users4 VALUES ('onlyAddress')")
    let res = con.execute("SELECT homeAddress FROM users4")
    var raised = false
    try:
      discard res.toSeq(User)
    except ValueError:
      raised = true
    check raised

  test "ToSeq missing Option field becomes none":
    let db = newDatabase()
    let con = db.connect()
    con.execute("CREATE TABLE users5 (homeAddress VARCHAR)")
    con.execute("INSERT INTO users5 VALUES ('addrOnly')")
    let res = con.execute("SELECT homeAddress FROM users5")
    let rows = res.toSeq(UserOpt)
    check rows.len == 1
    check rows[0].homeAddress == "addrOnly"
    check rows[0].age.isNone
    check rows[0].nickname.isNone

  test "Chunk-level ToSeq":
    let db = newDatabase()
    let con = db.connect()
    con.execute("CREATE TABLE users6 (homeAddress VARCHAR, age BIGINT)")
    con.execute("INSERT INTO users6 VALUES ('a', 1), ('b', 2)")
    let res = con.execute("SELECT homeAddress, age FROM users6 ORDER BY age")
    var all: seq[User] = @[]
    for chunk in res:
      let part = chunk.toSeq(User)
      all.add(part)
    check all.len == 2
    check all[0].age == 1

  test "Streaming ToSeq":
    let db = newDatabase()
    let con = db.connect()
    con.execute("CREATE TABLE users7 (homeAddress VARCHAR, age BIGINT)")
    con.execute("INSERT INTO users7 VALUES ('s1', 10), ('s2', 20)")
    var stmt = con.newStatement("SELECT homeAddress, age FROM users7 ORDER BY age")
    let users = con.executeStreaming(stmt).toSeq(User)
    check users.len == 2
    check users[1].age == 20

  test "createTable + appendRows round-trip":
    let db = newDatabase()
    let con = db.connect()
    con.createTable("users8", User)
    con.appendRows("users8", @[User(homeAddress: "p1", age: 99)])
    let res = con.execute("SELECT homeAddress, age FROM users8")
    let users = res.toSeq(User)
    check users.len == 1
    check users[0].homeAddress == "p1"
    check users[0].age == 99

  test "appendRows and ToSeq preserve enum labels":
    let db = newDatabase()
    let con = db.connect()
    con.execute("CREATE TABLE moods (mood ENUM ('excited', 'calm'))")
    con.appendRows("moods", @[MoodRow(mood: calm)])
    let rows = con.execute("SELECT mood FROM moods").toSeq(MoodRow)
    check rows.len == 1
    check rows[0].mood == calm

  test "logicalTypeFor supports tuples":
    let lt = logicalTypeFor(tuple[city: string, zip: int32])
    check lt != nil
    check lt.childNames != nil
    check lt.childNames[] == @["city", "zip"]

  test "ToSeq decodes UUID fields":
    let con = newDatabase().connect()
    let expected = initUuid("a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11")
    let rows = con.execute(
      "SELECT 'a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11'::UUID AS id"
    ).toSeq(UuidRow)
    check rows.len == 1
    check rows[0].id == expected

  test "ToSeq reuses list destination storage":
    let con = newDatabase().connect()
    let rows = con.execute("SELECT [1, 2, 3]::INTEGER[] AS xs").toSeq(ListRow)
    check rows == @[ListRow(xs: @[1'i32, 2, 3])]

  test "ToSeq decodes nested structs":
    let con = newDatabase().connect()
    let rows = con.execute(
      "SELECT 3::BIGINT AS id, {'city': 'Paris', 'zip': 75001} AS address"
    ).toSeq(AddressRow)
    check rows == @[
      AddressRow(id: 3, address: Address(city: "Paris", zip: 75001))]

  test "items decodes rows without a result sequence":
    let con = newDatabase().connect()
    var ages: seq[int64] = @[]
    for row in con.execute("SELECT 'x' AS homeAddress, 7::BIGINT AS age").rows(User):
      ages.add(row.age)
    check ages == @[7'i64]

  test "toSeqInto reuses the destination sequence":
    let con = newDatabase().connect()
    var rows = @[User(homeAddress: "old", age: 0)]
    let queryResult = con.execute(
      "SELECT 'new' AS homeAddress, 8::BIGINT AS age"
    )
    queryResult.toSeqInto(rows)
    check rows == @[User(homeAddress: "new", age: 8)]

  test "ToSeq and rows decode DecimalType fields":
    let con = newDatabase().connect()
    type DecimalPair = object
      p10: DecimalType
      p38: DecimalType
    let sql = """
      SELECT 12.34::DECIMAL(10, 2) AS p10,
        123456789012345678.0123456789::DECIMAL(38, 10) AS p38
    """
    let rows = con.execute(sql).toSeq(DecimalPair)
    check rows.len == 1
    check $rows[0].p10 == "12.34"
    check rows[0].p10 == newDecimal("12.34")
    check $rows[0].p38 == "123456789012345678.0123456789"
    check rows[0].p38 == newDecimal("123456789012345678.0123456789")

    var iterated: seq[DecimalPair] = @[]
    for row in con.execute(sql).rows(DecimalPair):
      iterated.add(row)
    check iterated == rows

  test "Streaming result decodes DecimalType fields":
    let con = newDatabase().connect()
    let stmt = con.newStatement("""
      SELECT 1::BIGINT AS id, 1.25::DECIMAL(10, 2) AS price
      UNION ALL
      SELECT 2::BIGINT, 99.99::DECIMAL(10, 2)
      ORDER BY id
    """)
    let rows = con.executeStreaming(stmt).toSeq(DecimalRow)
    check rows.len == 2
    check $rows[0].price == "1.25"
    check $rows[1].price == "99.99"

    let stmt2 = con.newStatement("""
      SELECT 1::BIGINT AS id, 5.50::DECIMAL(10, 2) AS price
    """)
    var streamed: seq[DecimalRow] = @[]
    for row in con.executeStreaming(stmt2).rows(DecimalRow):
      streamed.add(row)
    check streamed.len == 1
    check $streamed[0].price == "5.50"

  test "Option[DecimalType] reads NULL as none":
    let con = newDatabase().connect()
    type DecimalOptRow = object
      price: Option[DecimalType]
    let rows = con.execute("""
      SELECT 1 AS k, NULL::DECIMAL(10, 2) AS price
      UNION ALL
      SELECT 2, 3.50::DECIMAL(10, 2)
      ORDER BY k
    """).toSeq(DecimalOptRow)
    check rows.len == 2
    check rows[0].price.isNone
    check rows[1].price == some(newDecimal("3.50"))

  test "Nested STRUCT decodes DecimalType fields":
    let con = newDatabase().connect()
    type Money = object
      amount: DecimalType
      currency: string
    type Order = object
      id: int64
      total: Money
    let order = con.execute("""
      SELECT 7::BIGINT AS id,
        {'amount': 123.45::DECIMAL(10, 2), 'currency': 'USD'} AS total
    """).toSeq(Order)[0]
    check order.id == 7
    check order.total.currency == "USD"
    check $order.total.amount == "123.45"
    check order.total.amount == newDecimal("123.45")

  test "LIST of DECIMAL decodes into seq[DecimalType]":
    let con = newDatabase().connect()
    type Prices = object
      xs: seq[DecimalType]
    let rows = con.execute("""
      SELECT [1.25, 2.50]::DECIMAL(10, 2)[] AS xs
    """).toSeq(Prices)
    check rows.len == 1
    check rows[0].xs.len == 2
    check $rows[0].xs[0] == "1.25"
    check $rows[0].xs[1] == "2.50"
    check rows[0].xs[0] == newDecimal("1.25")
    check rows[0].xs[1] == newDecimal("2.50")

  test "DecimalType field rejects NULL and non-DECIMAL columns":
    let con = newDatabase().connect()
    var nullRaised = false
    try:
      discard con.execute(
        "SELECT 1::BIGINT AS id, NULL::DECIMAL(10, 2) AS price"
      ).toSeq(DecimalRow)
    except ValueError:
      nullRaised = true
    check nullRaised

    var kindRaised = false
    try:
      discard con.execute(
        "SELECT 1::BIGINT AS id, 1.5::DOUBLE AS price"
      ).toSeq(DecimalRow)
    except ValueError:
      kindRaised = true
    check kindRaised

  test "Table and OrderedTable fields decode MAP columns":
    let con = newDatabase().connect()
    type MapRow = object
      id: int64
      attrs: tbl.Table[string, int32]
      ordered: tbl.OrderedTable[string, int32]
    let row = con.execute("""
      SELECT 1::BIGINT AS id,
        MAP {'a': 1::INTEGER, 'b': 2::INTEGER} AS attrs,
        MAP {'z': 10::INTEGER, 'a': 20::INTEGER, 'm': 30::INTEGER} AS ordered
    """).toSeq(MapRow)[0]
    check row.id == 1
    check row.attrs.len == 2
    check row.attrs["a"] == 1'i32
    check row.attrs["b"] == 2'i32
    var orderedKeys: seq[string] = @[]
    for k, v in row.ordered:
      orderedKeys.add(k)
    check orderedKeys == @["z", "a", "m"]
    check row.ordered["z"] == 10'i32
    check row.ordered["m"] == 30'i32

  test "Table field decodes empty, NULL, and nullable maps":
    let con = newDatabase().connect()
    type MapOptRow = object
      attrs: tbl.Table[string, int32]
      maybe: Option[tbl.Table[string, int32]]
    let rows = con.execute("""
      SELECT MAP([]::VARCHAR[], []::INTEGER[]) AS attrs,
        MAP {'k': 5::INTEGER} AS maybe
      UNION ALL
      SELECT MAP {}::MAP(VARCHAR, INTEGER),
        NULL::MAP(VARCHAR, INTEGER)
    """).toSeq(MapOptRow)
    check rows.len == 2
    var sawSome = false
    var sawNone = false
    for row in rows:
      check row.attrs.len == 0
      if row.maybe.isSome:
        sawSome = true
        check row.maybe.get().len == 1
        check row.maybe.get()["k"] == 5'i32
      else:
        sawNone = true
    check sawSome
    check sawNone

  test "Table field decodes with DecimalType values":
    let con = newDatabase().connect()
    type DecimalMapRow = object
      prices: tbl.Table[string, DecimalType]
    let row = con.execute("""
      SELECT MAP {'x': 12.34::DECIMAL(10, 2),
        'y': 0.50::DECIMAL(10, 2)} AS prices
    """).toSeq(DecimalMapRow)[0]
    check row.prices.len == 2
    check $row.prices["x"] == "12.34"
    check $row.prices["y"] == "0.50"
    check row.prices["x"] == newDecimal("12.34")

  test "Table field inside nested STRUCT decodes":
    let con = newDatabase().connect()
    type NamedMaps = object
      label: string
      attrs: tbl.Table[string, int32]
    type NestedMapRow = object
      id: int64
      nested: NamedMaps
    let row = con.execute("""
      SELECT 4::BIGINT AS id,
        {'label': 'n', 'attrs': MAP {'k': 9::INTEGER}} AS nested
    """).toSeq(NestedMapRow)[0]
    check row.id == 4
    check row.nested.label == "n"
    check row.nested.attrs.len == 1
    check row.nested.attrs["k"] == 9'i32

  test "Table field validates MAP kind and key/value kinds":
    let con = newDatabase().connect()
    type MapRow = object
      attrs: tbl.Table[string, int32]
    var nonMapRaised = false
    try:
      discard con.execute("SELECT 'x'::VARCHAR AS attrs").toSeq(MapRow)
    except ValueError:
      nonMapRaised = true
    check nonMapRaised

    var valueKindRaised = false
    try:
      discard con.execute(
        "SELECT MAP {'a': 1::BIGINT} AS attrs"
      ).toSeq(MapRow)
    except ValueError:
      valueKindRaised = true
    check valueKindRaised

    var keyKindRaised = false
    try:
      discard con.execute(
        "SELECT MAP {1::INTEGER: 1::INTEGER} AS attrs"
      ).toSeq(MapRow)
    except ValueError:
      keyKindRaised = true
    check keyKindRaised

  test "Streaming and toSeqInto decode Table fields":
    let con = newDatabase().connect()
    type MapRow = object
      id: int64
      attrs: tbl.OrderedTable[string, int32]
    let stmt = con.newStatement("""
      SELECT 1::BIGINT AS id, MAP {'a': 1::INTEGER, 'b': 2::INTEGER} AS attrs
      UNION ALL
      SELECT 2::BIGINT, MAP {'c': 3::INTEGER}
      ORDER BY id
    """)
    let rows = con.executeStreaming(stmt).toSeq(MapRow)
    check rows.len == 2
    check rows[0].attrs["a"] == 1'i32
    check rows[1].attrs["c"] == 3'i32

    let stmt2 = con.newStatement("""
      SELECT 7::BIGINT AS id, MAP {'x': 9::INTEGER} AS attrs
    """)
    var streamed: seq[MapRow] = @[]
    for row in con.executeStreaming(stmt2).rows(MapRow):
      streamed.add(row)
    check streamed.len == 1
    check streamed[0].attrs["x"] == 9'i32

    var into: seq[MapRow] = @[]
    con.execute("SELECT 8::BIGINT AS id, MAP {'y': 4::INTEGER} AS attrs"
      ).toSeqInto(into)
    check into.len == 1
    check into[0].attrs["y"] == 4'i32

suite "Test struct_mapping — tuple rows":

  test "anonymous tuples decode positionally via rows and toSeq":
    let con = newDatabase().connect()
    let res = con.execute("""
      SELECT 1::BIGINT AS id, 'Ada' AS name
      UNION ALL
      SELECT 2::BIGINT, 'Linus'
      ORDER BY 1
    """)
    var got: seq[(int64, string)] = @[]
    for (id, name) in res.rows((int64, string)):
      got.add((id, name))
    check got == @[(1'i64, "Ada"), (2'i64, "Linus")]

    let materialized = con.execute("""
      SELECT 1::BIGINT AS id, 'Ada' AS name
      UNION ALL
      SELECT 2::BIGINT, 'Linus'
      ORDER BY 1
    """).toSeq((int64, string))
    check materialized == got

  test "named tuples decode positionally":
    let con = newDatabase().connect()
    type PersonRow = tuple[id: int64, name: string]
    let rows = con.execute(
      "SELECT 3::BIGINT, 'Grace'"
    ).toSeq(PersonRow)
    check rows.len == 1
    check rows[0].id == 3
    check rows[0].name == "Grace"

  test "tuple fields support Option, seq, nested objects, DecimalType, Table":
    let con = newDatabase().connect()
    type
      Address = object
        city: string
        zip: int32
    let row = con.execute("""
      SELECT 7::BIGINT AS id,
        NULL::VARCHAR AS nickname,
        [1, 2]::INTEGER[] AS scores,
        {'city': 'Paris', 'zip': 75001} AS address,
        12.34::DECIMAL(10, 2) AS price,
        MAP {'k': 9::INTEGER} AS attrs
    """).toSeq((
      int64, Option[string], seq[int32], Address, DecimalType,
      tbl.Table[string, int32]
    ))[0]
    check row[0] == 7
    check row[1].isNone
    check row[2] == @[1'i32, 2'i32]
    check row[3] == Address(city: "Paris", zip: 75001)
    check $row[4] == "12.34"
    check row[5]["k"] == 9'i32

  test "tuple decodes a SQL NULL Option and some value":
    let con = newDatabase().connect()
    let rows = con.execute("""
      SELECT 1::BIGINT, NULL::INTEGER
      UNION ALL
      SELECT 2::BIGINT, 5::INTEGER
      ORDER BY 1
    """).toSeq((int64, Option[int32]))
    check rows[0][1].isNone
    check rows[1][1] == some(5'i32)

  test "tuple arity mismatch raises ValueError":
    let con = newDatabase().connect()
    expect ValueError:
      discard con.execute("SELECT 1::BIGINT, 2::BIGINT").toSeq((int64,))
    expect ValueError:
      discard con.execute("SELECT 1::BIGINT").toSeq((int64, string))
    expect ValueError:
      for _ in con.execute("SELECT 1::BIGINT").rows((int64, string)):
        discard

  test "streaming results decode tuples via toSeq, rows and toSeqInto":
    let con = newDatabase().connect()
    let stmt = con.newStatement("""
      SELECT 1::BIGINT AS id, 'a' AS name
      UNION ALL
      SELECT 2::BIGINT, 'b'
      ORDER BY 1
    """)
    let rows = con.executeStreaming(stmt).toSeq((int64, string))
    check rows == @[(1'i64, "a"), (2'i64, "b")]

    let stmt2 = con.newStatement("""
      SELECT 3::BIGINT, 'c' UNION ALL SELECT 4::BIGINT, 'd' ORDER BY 1
    """)
    var streamed: seq[(int64, string)] = @[]
    for (id, name) in con.executeStreaming(stmt2).rows((int64, string)):
      streamed.add((id, name))
    check streamed == @[(3'i64, "c"), (4'i64, "d")]

    let stmt3 = con.newStatement("""
      SELECT 5::BIGINT, 'e' UNION ALL SELECT 6::BIGINT, 'f' ORDER BY 1
    """)
    var into: seq[(int64, string)] = @[]
    con.executeStreaming(stmt3).toSeqInto(into)
    check into == @[(5'i64, "e"), (6'i64, "f")]

  test "chunk-level toSeq and rows decode tuples":
    let con = newDatabase().connect()
    let res = con.execute("""
      SELECT 1::BIGINT, 'x' UNION ALL SELECT 2::BIGINT, 'y' ORDER BY 1
    """)
    var chunkRows: seq[(int64, string)] = @[]
    for chunk in res:
      chunkRows.add(chunk.toSeq((int64, string)))
      for row in chunk.rows((int64, string)):
        check row[0] == 1'i64 or row[0] == 2'i64
    check chunkRows == @[(1'i64, "x"), (2'i64, "y")]
