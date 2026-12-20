import unittest2
import std/[options, strutils, times]
import ../src/[nimdrake, seq_source]

proc defaultExpr(con: Connection, table, column: string): string =
  for chunk in con.execute("DESCRIBE " & quoteIdent(table)):
    let names = chunk.bindAs(0, DuckType.Varchar)
    let defaults = chunk.bindAs(4, DuckType.Varchar)
    for i in 0 ..< chunk.len:
      if names[i] == column:
        return defaults[i]

type
  User = object
    id {.primaryKey.}: int64
    fullName {.sqlName: "full_name".}: string
    email {.notNull, unique.}: string
    createdAt {.sqlDefault: "current_timestamp".}: Timestamp

  CreatedUser = object
    id {.primaryKey.}: int64
    fullName {.sqlName: "full_name".}: string
    email {.notNull, unique.}: string
    createdAt {.sqlDefault: "current_timestamp".}: Option[Timestamp]

  DateTimeRow = object
    id: int64
    seenAt: DateTime

  OptionTimestampRow = object
    id: int64
    createdAt: Option[Timestamp]

  NumericDefaultRow = object
    id: int64
    answer {.sqlDefault: "42".}: Option[int32]

  PlainOptionRow = object
    id: int64
    note: Option[string]

  ByNameUser = object
    id: int64
    createdAt {.sqlName: "created_at", sqlDefault: "current_timestamp".}: Option[Timestamp]
    email: string

  NestedStampRow = object
    id: int64
    stamps: seq[Timestamp]

  SeqPerson = object
    id: int64
    created: DateTime

suite "appendRows uninitialized temporal values and sqlDefault":

  test "uninitialized Timestamp field raises ValueError naming field and table":
    let con = newDatabase().connect()
    con.createTable("users", User)
    var message = ""
    try:
      con.appendRows("users", @[
        User(id: 3, fullName: "Grace", email: "g@x.test")])
    except ValueError as e:
      message = e.msg
    check "createdAt" in message
    check "users" in message
    check "uninitialized Timestamp" in message
    check "Option[Timestamp]" in message
    check con.execute(
      "SELECT count(*) FROM users").scalar(DuckType.BigInt) == 0'i64

  test "uninitialized DateTime field raises ValueError naming field and table":
    let con = newDatabase().connect()
    con.createTable("dt_events", DateTimeRow)
    var message = ""
    try:
      con.appendRows("dt_events", @[DateTimeRow(id: 1)])
    except ValueError as e:
      message = e.msg
    check "seenAt" in message
    check "dt_events" in message
    check "uninitialized DateTime" in message
    check con.execute(
      "SELECT count(*) FROM dt_events").scalar(DuckType.BigInt) == 0'i64

  test "Option[Timestamp] some(uninitialized) raises ValueError":
    let con = newDatabase().connect()
    con.createTable("opt_ts", OptionTimestampRow)
    var message = ""
    try:
      con.appendRows("opt_ts", @[
        OptionTimestampRow(id: 1, createdAt: some(default(Timestamp)))])
    except ValueError as e:
      message = e.msg
    check "createdAt" in message
    check "opt_ts" in message
    check "uninitialized Timestamp" in message
    check con.execute(
      "SELECT count(*) FROM opt_ts").scalar(DuckType.BigInt) == 0'i64

  test "Option[Timestamp] none uses DEFAULT; some stores the value":
    let con = newDatabase().connect()
    con.createTable("created_users", CreatedUser)
    check newTableDescription(
      con, "created_users").columnHasDefault(3)
    con.appendRows("created_users", @[
      CreatedUser(id: 1, fullName: "Ada", email: "ada@x.test",
        createdAt: none(Timestamp)),
    ])
    let setDefault = con.execute(
      "SELECT createdAt IS NOT NULL FROM created_users WHERE id = 1"
    ).scalar(DuckType.Boolean)
    check setDefault
    let defaultTs = con.execute(
      "SELECT createdAt FROM created_users WHERE id = 1"
    ).scalar(DuckType.Timestamp)
    let delta = abs(defaultTs.toTime.toUnix - getTime().toUnix)
    check delta < 86400  # allow any local UTC offset

    let explicitTs = Timestamp(
      dateTime(2024, mJan, 15, 10, 30, 0, zone = utc()))
    con.appendRows("created_users", @[
      CreatedUser(id: 2, fullName: "Grace", email: "grace@x.test",
        createdAt: some(explicitTs)),
    ])
    let stored = con.execute(
      "SELECT createdAt FROM created_users WHERE id = 2"
    ).scalar(DuckType.Timestamp)
    check stored == explicitTs

  test "Option field without sqlDefault keeps NULL for none":
    let con = newDatabase().connect()
    con.createTable("plain_options", PlainOptionRow)
    con.appendRows("plain_options", @[PlainOptionRow(id: 1, note: none(string))])
    check con.execute(
      "SELECT note IS NULL FROM plain_options WHERE id = 1"
    ).scalar(DuckType.Boolean)

  test "numeric sqlDefault on Option none emits DEFAULT":
    let con = newDatabase().connect()
    con.createTable("numeric_defaults", NumericDefaultRow)
    check newTableDescription(con, "numeric_defaults").columnHasDefault(1)
    check defaultExpr(con, "numeric_defaults", "answer") == "42"
    con.appendRows("numeric_defaults", @[
      NumericDefaultRow(id: 1, answer: none(int32)),
      NumericDefaultRow(id: 2, answer: some(7'i32)),
    ])
    check con.execute(
      "SELECT answer FROM numeric_defaults WHERE id = 1"
    ).scalar(DuckType.Integer) == 42'i32
    check con.execute(
      "SELECT answer FROM numeric_defaults WHERE id = 2"
    ).scalar(DuckType.Integer) == 7'i32

  test "by-name mapped path emits DEFAULT for sqlDefault Option none":
    let con = newDatabase().connect()
    con.execute("""
      CREATE TABLE users_by_name (
        email VARCHAR,
        created_at TIMESTAMP DEFAULT current_timestamp,
        id BIGINT
      )
    """)
    con.appendRows("users_by_name", @[
      ByNameUser(id: 1, email: "ada@x.test", createdAt: none(Timestamp)),
    ])
    check con.execute(
      "SELECT created_at IS NOT NULL AND email = 'ada@x.test' " &
      "FROM users_by_name WHERE id = 1").scalar(DuckType.Boolean)
    check con.execute(
      "SELECT count(*) FROM users_by_name").scalar(DuckType.BigInt) == 1'i64

  test "by-name mapped path rejects an uninitialized Timestamp field":
    let con = newDatabase().connect()
    con.execute("""
      CREATE TABLE users_by_name_bad (
        email VARCHAR,
        created_at TIMESTAMP,
        id BIGINT
      )
    """)
    var message = ""
    try:
      con.appendRows("users_by_name_bad", @[
        ByNameUser(id: 1, email: "ada@x.test",
          createdAt: some(default(Timestamp)))])
    except ValueError as e:
      message = e.msg
    check "createdAt" in message
    check "users_by_name_bad" in message
    check con.execute(
      "SELECT count(*) FROM users_by_name_bad").scalar(
        DuckType.BigInt) == 0'i64

  test "iterator and callback overloads honor sqlDefault defaults":
    let con = newDatabase().connect()
    con.createTable("iter_defaults", CreatedUser)
    iterator generated(): CreatedUser {.closure.} =
      yield CreatedUser(id: 1, fullName: "Ada", email: "ada@x.test",
        createdAt: none(Timestamp))
    con.appendRows("iter_defaults", generated)

    con.createTable("cb_defaults", CreatedUser)
    con.appendRows("cb_defaults",
      proc(emit: proc(row: CreatedUser) {.closure.}) {.closure.} =
        emit(CreatedUser(id: 2, fullName: "Grace", email: "grace@x.test",
          createdAt: none(Timestamp))))

    check con.execute(
      "SELECT createdAt IS NOT NULL FROM iter_defaults WHERE id = 1"
    ).scalar(DuckType.Boolean)
    check con.execute(
      "SELECT createdAt IS NOT NULL FROM cb_defaults WHERE id = 2"
    ).scalar(DuckType.Boolean)

  test "iterator overload rejects uninitialized Timestamp":
    let con = newDatabase().connect()
    con.createTable("iter_bad", User)
    iterator generated(): User {.closure.} =
      yield User(id: 1, fullName: "Ada", email: "ada@x.test")
    var message = ""
    try:
      con.appendRows("iter_bad", generated)
    except ValueError as e:
      message = e.msg
    check "createdAt" in message
    check "iter_bad" in message
    check con.execute(
      "SELECT count(*) FROM iter_bad").scalar(DuckType.BigInt) == 0'i64

  test "manual appender append rejects uninitialized DateTime and Timestamp":
    let con = newDatabase().connect()
    con.execute("CREATE TABLE events (ts TIMESTAMP)")
    var app = con.newAppender("events")
    var dtMessage = ""
    try:
      app.append(default(DateTime))
    except ValueError as e:
      dtMessage = e.msg
    check "uninitialized" in dtMessage
    var tsMessage = ""
    try:
      app.append(default(Timestamp))
    except ValueError as e:
      tsMessage = e.msg
    check "uninitialized" in tsMessage
    app.append(dateTime(2024, mJan, 15, 10, 30, 0, zone = utc()))
    app.endRow()
    app.close()
    check con.execute(
      "SELECT count(*) FROM events").scalar(DuckType.BigInt) == 1'i64

  test "bindVal rejects uninitialized DateTime and Timestamp":
    let con = newDatabase().connect()
    var dtMessage = ""
    try:
      discard con.execute("SELECT ?", (default(DateTime),))
    except ValueError as e:
      dtMessage = e.msg
    check "uninitialized" in dtMessage
    var tsMessage = ""
    try:
      discard con.execute("SELECT ?", (default(Timestamp),))
    except ValueError as e:
      tsMessage = e.msg
    check "uninitialized" in tsMessage

  test "nested toNimValue rejects uninitialized Timestamp":
    let con = newDatabase().connect()
    con.createTable("nested_stamps", NestedStampRow)
    var message = ""
    try:
      con.appendRows("nested_stamps", @[
        NestedStampRow(id: 1, stamps: @[default(Timestamp)])])
    except ValueError as e:
      message = e.msg
    check "uninitialized" in message
    check con.execute(
      "SELECT count(*) FROM nested_stamps").scalar(DuckType.BigInt) == 0'i64

  test "register(seq) rejects an uninitialized DateTime field":
    let con = newDatabase().connect()
    let bad = @[
      SeqPerson(id: 1, created: dateTime(2024, mJan, 15, zone = utc())),
      SeqPerson(id: 2),
    ]
    var message = ""
    try:
      con.register(bad, name = "bad_people")
    except ValueError as e:
      message = e.msg
    check "uninitialized" in message
    check message.contains("DateTime")
    var sourceMessage = ""
    try:
      discard toSeqSource(bad)
    except ValueError as e:
      sourceMessage = e.msg
    check "uninitialized" in sourceMessage
