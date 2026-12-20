import unittest2
import std/[options, strutils, tables as tbl]
import ../src/nimdrake

type
  DescribedColumn = tuple[name, typeName, nullable, key, defaultExpr: string]

proc describe(con: Connection, table: string): seq[DescribedColumn] =
  for chunk in con.execute("DESCRIBE " & quoteIdent(table)):
    let names = chunk.bindAs(0, DuckType.Varchar)
    let types = chunk.bindAs(1, DuckType.Varchar)
    let nulls = chunk.bindAs(2, DuckType.Varchar)
    let keys = chunk.bindAs(3, DuckType.Varchar)
    let defaults = chunk.bindAs(4, DuckType.Varchar)
    for i in 0 ..< chunk.len:
      result.add((names[i], types[i], nulls[i], keys[i], defaults[i]))

proc described(con: Connection, table: string):
    tbl.Table[string, DescribedColumn] =
  result = initTable[string, DescribedColumn]()
  for col in con.describe(table):
    result[col.name] = col

type
  Account = object
    id {.primaryKey.}: int64
    fullName {.sqlName: "full_name".}: string
    email {.notNull, unique.}: string
    createdAt {.sqlDefault: "current_timestamp".}: Timestamp
    note: Option[string]

  Pair = object
    a {.primaryKey.}: int32
    b {.primaryKey.}: int32
    value: string

  Counter = object
    id {.primaryKey.}: int64
    count {.sqlDefault: "7".}: int32

  Product = object
    id {.primaryKey.}: int64
    price {.sqlName: "unit_price", duckDecimal(10, 2).}: DecimalType
    label {.sqlName: "label", notNull, unique,
      sqlDefault: "'none'".}: string

  Simple = object
    id: int64

suite "DDL field pragmas and connection existence checks":

  test "sqlTypeFor and logicalTypeFor honor sqlName at every level":
    type
      Address = object
        cityName {.sqlName: "city".}: string
        zip: int32
      Person = object
        fullName {.sqlName: "full_name".}: string
        homeAddress {.sqlName: "home".}: Address

    check sqlTypeFor(Address) ==
      "STRUCT(\"city\" VARCHAR, \"zip\" INTEGER)"
    check sqlTypeFor(Person) == "STRUCT(\"full_name\" VARCHAR, " &
      "\"home\" STRUCT(\"city\" VARCHAR, \"zip\" INTEGER))"
    let personType = logicalTypeFor(Person)
    check personType.toDuckType == DuckType.Struct
    check personType.childNames[] == @["full_name", "home"]
    let addressType = logicalTypeFor(Address)
    check addressType.childNames[] == @["city", "zip"]

  test "fieldColumnNames returns sqlName-aware column names":
    type Renamed = object
      id {.primaryKey.}: int64
      fullName {.sqlName: "full_name".}: string
      plain: string

    check fieldColumnNames(Renamed) == @["id", "full_name", "plain"]
    const compileTimeNames = fieldColumnNames(Renamed)
    check compileTimeNames == @["id", "full_name", "plain"]
    check fieldColumnNames(tuple[a: int32, b: string]) == @["a", "b"]

  test "createType honors sqlName in nested STRUCT member names":
    let con = newDatabase().connect()
    type Renamed = object
      alpha {.sqlName: "first_name".}: string
      beta: int32

    let lt = con.createType(Renamed, "renamed_t", orReplace = true)
    check lt.toDuckType == DuckType.Struct
    check con.execute(
      "SELECT ({'first_name': 'Ada', 'beta': 2}::renamed_t).first_name"
    ).scalar(DuckType.Varchar) == "Ada"

  test "createTable emits sqlName, constraints and defaults":
    let con = newDatabase().connect()
    con.createTable("account", Account)
    let cols = con.described("account")
    check cols.len == 5
    check cols["id"].typeName == "BIGINT"
    check cols["id"].nullable == "NO"
    check cols["id"].key == "PRI"
    check cols["full_name"].typeName == "VARCHAR"
    check cols["full_name"].nullable == "YES"
    check cols["email"].nullable == "NO"
    check cols["email"].key == "UNI"
    check cols["createdAt"].typeName == "TIMESTAMP"
    check cols["createdAt"].defaultExpr == "current_timestamp"
    check cols.hasKey("fullName") == false

  test "constraint pragmas combine with duckDecimal and sqlName":
    let con = newDatabase().connect()
    con.createTable("product", Product)
    let cols = con.described("product")
    check cols["id"].key == "PRI"
    check cols["unit_price"].typeName == "DECIMAL(10,2)"
    check cols["label"].nullable == "NO"
    check cols["label"].key == "UNI"
    check cols["label"].defaultExpr == "'none'"

    con.execute("INSERT INTO product (id, unit_price) VALUES (1, 9.99)")
    let rows = con.execute("SELECT * FROM product").toSeq(Product)
    check rows.len == 1
    check rows[0].id == 1
    check $rows[0].price == "9.99"
    check rows[0].label == "none"

  test "primary key, not null and unique violations raise OperationError":
    let con = newDatabase().connect()
    con.createTable("account", Account)
    con.execute("""
      INSERT INTO account (id, full_name, email)
      VALUES (1, 'Ada', 'ada@example.test')
    """)
    expect OperationError:
      con.execute("""
        INSERT INTO account (id, full_name, email)
        VALUES (1, 'Grace', 'grace@example.test')
      """)
    expect OperationError:
      con.execute("""
        INSERT INTO account (id, full_name, email)
        VALUES (2, 'Grace', NULL)
      """)
    expect OperationError:
      con.execute("""
        INSERT INTO account (id, full_name, email)
        VALUES (2, 'Grace', 'ada@example.test')
      """)
    check con.execute("SELECT count(*) FROM account").scalar(
      DuckType.BigInt) == 1

  test "sqlDefault is applied when SQL omits the column":
    let con = newDatabase().connect()
    con.createTable("account", Account)
    con.execute("""
      INSERT INTO account (id, full_name, email)
      VALUES (1, 'Ada', 'ada@example.test')
    """)
    let row = con.execute("SELECT * FROM account").toSeq(Account)[0]
    check row.id == 1
    check row.fullName == "Ada"
    check row.email == "ada@example.test"
    check not ($row.createdAt).startsWith("0001")
    check row.note.isNone

    con.createTable("counter", Counter)
    con.execute("INSERT INTO counter (id) VALUES (1)")
    check con.execute("SELECT count FROM counter WHERE id = 1").scalar(
      DuckType.Integer) == 7'i32
    let counter = con.execute("SELECT * FROM counter").toSeq(Counter)[0]
    check counter.count == 7'i32

  test "composite primary key is a table constraint in field order":
    let con = newDatabase().connect()
    con.createTable("pair", Pair)
    let constraints = con.execute("""
      SELECT constraint_type, array_to_string(constraint_column_names, ',') AS cols
      FROM duckdb_constraints()
      WHERE table_name = 'pair'
      ORDER BY constraint_type, cols
    """)
    var foundComposite = false
    for chunk in constraints:
      let kinds = chunk.bindAs(0, DuckType.Varchar)
      let cols = chunk.bindAs(1, DuckType.Varchar)
      for i in 0 ..< chunk.len:
        if kinds[i] == "PRIMARY KEY":
          check cols[i] == "a,b"
          foundComposite = true
    check foundComposite

    con.execute("INSERT INTO pair VALUES (1, 1, 'one'), (1, 2, 'two')")
    expect OperationError:
      con.execute("INSERT INTO pair VALUES (1, 1, 'dup')")
    check con.execute("SELECT count(*) FROM pair").scalar(
      DuckType.BigInt) == 2

  test "sqlName round trip through createTable, SQL insert and toSeq":
    type
      Address = object
        cityName {.sqlName: "city".}: string
        zip: int32
      Person = object
        id: int64
        fullName {.sqlName: "full_name".}: string
        home {.sqlName: "home_address".}: Address

    let con = newDatabase().connect()
    con.createTable("person", Person)
    let cols = con.described("person")
    check cols.hasKey("full_name")
    check cols["home_address"].typeName ==
      "STRUCT(city VARCHAR, zip INTEGER)"
    con.execute("""
      INSERT INTO person VALUES
        (1, 'Ada', {'city': 'Paris', 'zip': 75000})
    """)
    let rows = con.execute("SELECT * FROM person").toSeq(Person)
    check rows.len == 1
    check rows[0].id == 1
    check rows[0].fullName == "Ada"
    check rows[0].home.cityName == "Paris"
    check rows[0].home.zip == 75000

    # Case-insensitive fallback still applies to sqlName lookups.
    let upper = con.execute("""
      SELECT 2::BIGINT AS ID, 'Grace' AS FULL_NAME,
        {'CITY': 'Rome', 'zip': 1::INTEGER} AS HOME_ADDRESS
    """).toSeq(Person)
    check upper[0].fullName == "Grace"
    check upper[0].home.cityName == "Rome"

    # A single STRUCT column still decodes as the object itself.
    type Profile = object
      name {.sqlName: "full_name".}: string
    let profile = con.execute(
      "SELECT {'full_name': 'Lin' } AS profile").toSeq(Profile)
    check profile[0].name == "Lin"

  test "nested STRUCT constraint pragmas are compile-time errors":
    type
      InnerPk = object
        id {.primaryKey.}: int64
      InnerUnique = object
        e {.unique.}: string
      InnerDefault = object
        t {.sqlDefault: "1".}: int32
      InnerNotNull = object
        t {.notNull.}: string
      InnerNamed = object
        t {.sqlName: "renamed".}: string
      OuterPk = object
        inner: InnerPk
      OuterUnique = object
        inner: InnerUnique
      OuterDefault = object
        inner: InnerDefault
      OuterNotNull = object
        inner: InnerNotNull
      OuterNamed = object
        inner: InnerNamed
      EmptyName = object
        t {.sqlName: "".}: string

    let con = newDatabase().connect()
    check not compiles(sqlTypeFor(OuterPk))
    check not compiles(logicalTypeFor(OuterPk))
    check not compiles(createTable(con, "bad", OuterPk))
    check not compiles(sqlTypeFor(OuterUnique))
    check not compiles(sqlTypeFor(OuterDefault))
    check not compiles(sqlTypeFor(OuterNotNull))
    check not compiles(createTable(con, "bad", OuterUnique))
    check not compiles(createTable(con, "bad", OuterDefault))
    check not compiles(createTable(con, "bad", OuterNotNull))
    check not compiles(sqlTypeFor(EmptyName))
    check compiles(sqlTypeFor(OuterNamed))
    check sqlTypeFor(OuterNamed) ==
      "STRUCT(\"inner\" STRUCT(\"renamed\" VARCHAR))"
    # Constraint pragmas on a top-level object are ignored by STRUCT types.
    check sqlTypeFor(Account).startsWith("STRUCT(")

  test "ifNotExists keeps existing data and rejects orReplace combined":
    let con = newDatabase().connect()
    con.createTable("simple", Simple, ifNotExists = true)
    con.execute("INSERT INTO simple VALUES (5)")
    con.createTable("simple", Simple, ifNotExists = true)
    check con.execute("SELECT count(*) FROM simple").scalar(
      DuckType.BigInt) == 1
    expect ValueError:
      con.createTable("simple2", Simple, orReplace = true,
        ifNotExists = true)
    check not con.tableExists("simple2")

  test "connection tableExists and viewExists by schema":
    let con = newDatabase().connect()
    check not con.tableExists("people")
    check not con.viewExists("people")
    con.execute("CREATE TABLE people (id BIGINT)")
    con.execute("CREATE VIEW adults AS SELECT id FROM people")
    con.execute("CREATE SCHEMA archive")
    con.execute("CREATE TABLE archive.people (id BIGINT)")
    con.execute("CREATE VIEW archive.adults AS SELECT 1 AS id")

    check con.tableExists("people")
    check con.tableExists("PEOPLE")
    check con.tableExists("people", "archive")
    check not con.tableExists("adults")
    check con.viewExists("adults")
    check con.viewExists("ADULTS")
    check con.viewExists("adults", "archive")
    check not con.viewExists("people")
    check not con.tableExists("people", "missing")
    check not con.viewExists("adults", "missing")
    check not con.tableExists("adults", "archive")
    con.execute("DROP VIEW adults")
    check not con.viewExists("adults")
    con.execute("DROP TABLE people")
    check not con.tableExists("people")
    check con.tableExists("people", "archive")
