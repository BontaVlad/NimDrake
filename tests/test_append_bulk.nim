## Bulk `appendRows` fast path vs the row-by-row fallback: every supported
## field type, chunk-boundary row counts, reordered columns, casts, and defaults.
import unittest2
import std/[options, strutils, times]
import ../src/nimdrake

type
  Color = enum
    red, green, blue

  Tier = enum
    low = 1, mid = 5, high = 9

  AllRow = object
    b: bool
    i8: int8
    i16: int16
    i32: int32
    i64: int64
    u8: uint8
    u16: uint16
    u32: uint32
    u64: uint64
    f32: float32
    f64: float64
    shortStr: string
    longStr: string
    blob: seq[byte]
    huge: Int128
    uhuge: UInt128
    uid: Uuid
    dt: DateTime
    ts: Timestamp
    tm: Time
    iv: TimeInterval
    dec {.duckDecimal(12, 4).}: DecimalType
    decDefault: DecimalType
    color: Color
    tier: Tier
    optI: Option[int64]
    optStr: Option[string]
    optDec {.duckDecimal(10, 2).}: Option[DecimalType]
    optColor: Option[Color]
    optDt: Option[DateTime]

  SmallRow = object
    id: int64
    name: string
    score: float64

  CastRow = object
    id: int32
    name: string

  Pair[T] = object
    a: T
    b: string

  Shape = object
    id: int64
    case round: bool
    of true: radius: float64
    of false: side: int64

  DefaultRow = object
    id: int64
    label: string

  DefaultFieldRow = object
    id: int64
    retries {.sqlDefault: "7".}: Option[int32]

  EnumMismatchRow = object
    color: Color

  DecimalMismatchRow = object
    amount {.duckDecimal(10, 2).}: DecimalType

const
  AllSchema = "b BOOLEAN, i8 TINYINT, i16 SMALLINT, i32 INTEGER, " &
    "i64 BIGINT, u8 UTINYINT, u16 USMALLINT, u32 UINTEGER, u64 UBIGINT, " &
    "f32 FLOAT, f64 DOUBLE, shortStr VARCHAR, longStr VARCHAR, blob BLOB, " &
    "huge HUGEINT, uhuge UHUGEINT, uid UUID, dt TIMESTAMP, ts TIMESTAMP, " &
    "tm TIME, iv INTERVAL, dec DECIMAL(12,4), decDefault DECIMAL(18,3), " &
    "color ENUM('red','green','blue'), tier ENUM('low','mid','high'), " &
    "optI BIGINT, optStr VARCHAR, optDec DECIMAL(10,2), " &
    "optColor ENUM('red','green','blue'), optDt TIMESTAMP"
  AllColumns = "b, i8, i16, i32, i64, u8, u16, u32, u64, f32, f64, " &
    "shortStr, longStr, blob, huge, uhuge, uid, dt, ts, tm, iv, dec, " &
    "decDefault, color, tier, optI, optStr, optDec, optColor, optDt"

proc colorAt(i: int): Color =
  case i mod 3
  of 0: red
  of 1: green
  else: blue

proc tierAt(i: int): Tier =
  case i mod 3
  of 0: low
  of 1: mid
  else: high

proc allRows(count: int): seq[AllRow] =
  result = newSeq[AllRow](count)
  for i in 0 ..< count:
    let stamp = dateTime(2020 + i mod 5, mJan, 1 + i mod 27, 10, 30, 0,
      zone = utc())
    result[i] = AllRow(
      b: i mod 2 == 0,
      i8: int8(i mod 100 - 50),
      i16: int16(i mod 1000 - 500),
      i32: int32(i * 3),
      i64: int64(i) * 1_000_000_000'i64,
      u8: uint8(i mod 256),
      u16: uint16(i mod 1000),
      u32: uint32(i * 7),
      u64: uint64(i) * 2'u64,
      f32: float32(i) * 0.25'f32,
      f64: float64(i) * 0.125,
      shortStr: "s" & $i,
      longStr: "long_value_" & $i & "_padding",
      blob: if i mod 4 == 0: @[] else: @[byte(i mod 256), byte((i * 3) mod 256)],
      huge: i128(int64(i) * 1_000_000_000'i64),
      uhuge: u128(uint64(i) * 1_000_000_000'u64),
      uid: initUuid("00000000-0000-0000-0000-" & toHex(i, 12)),
      dt: stamp,
      ts: Timestamp(stamp),
      tm: initTime(int64(i mod 86400), NanosecondRange((i mod 1000) * 1_000_000)),
      iv: initTimeInterval(years = i mod 3, months = i mod 7,
        days = i mod 11, hours = i mod 5, minutes = i mod 59,
        seconds = i mod 59, microseconds = i mod 1000),
      dec: newDecimal($(i mod 100_000) & ".2500"),
      decDefault: newDecimal($(i mod 10_000) & ".125"),
      color: colorAt(i),
      tier: tierAt(i),
      optI: if i mod 3 == 0: none(int64) else: some(int64(i) * 17),
      optStr: if i mod 5 == 1: none(string)
        else: some((if i mod 2 == 0: "o" & $i else: "optional_long_" & $i)),
      optDec: if i mod 4 == 2: none(DecimalType)
        else: some(newDecimal($(i mod 1000) & ".50")),
      optColor: if i mod 6 == 0: none(Color) else: some(colorAt(i)),
      optDt: if i mod 7 == 3: none(DateTime) else: some(stamp),
    )

proc diffCount(con: Connection, left, right, cols: string): int64 =
  con.execute(
    "SELECT ((SELECT count(*) FROM (SELECT " & cols & " FROM " & left &
    " EXCEPT ALL SELECT " & cols & " FROM " & right & ")) + " &
    "(SELECT count(*) FROM (SELECT " & cols & " FROM " & right &
    " EXCEPT ALL SELECT " & cols & " FROM " & left & ")))::BIGINT"
  ).scalar(DuckType.BigInt)

proc appendBoth[R](con: Connection, name, schema, cols: string,
    rows: seq[R]) =
  ## `_bulk` has exactly the object fields; `_row` adds an unmatched column so
  ## the existing row-by-row path is chosen for the same rows.
  con.execute("CREATE TABLE " & name & "_bulk (" & schema & ")")
  con.execute("CREATE TABLE " & name & "_row (" & schema & ", __extra INTEGER)")
  con.appendRows(name & "_bulk", rows)
  con.appendRows(name & "_row", rows)
  check con.execute("SELECT count(*)::BIGINT FROM " & name & "_bulk"
    ).scalar(DuckType.BigInt) == rows.len.int64
  check diffCount(con, name & "_bulk", name & "_row", cols) == 0

suite "appendRows bulk DataChunk path":

  test "all supported field types match the row path at chunk boundaries":
    let con = newDatabase().connect()
    for count in [0, 1, 2047, 2048, 2049, 10_000]:
      appendBoth(con, "all_" & $count, AllSchema, AllColumns, allRows(count))

  test "reordered columns match the row path":
    let con = newDatabase().connect()
    var rows = newSeq[SmallRow](2049)
    for i in 0 ..< rows.len:
      rows[i] = SmallRow(id: int64(i), name: "name_" & $i,
        score: float64(i) * 0.5)
    appendBoth(con, "reordered", "score DOUBLE, name VARCHAR, id BIGINT",
      "score, name, id", rows)

  test "cast object field falls back to the row path":
    let con = newDatabase().connect()
    con.execute("CREATE TABLE cast_rows (id BIGINT, name VARCHAR)")
    var rows = newSeq[CastRow](2049)
    for i in 0 ..< rows.len:
      rows[i] = CastRow(id: int32(i), name: "cast_" & $i)
    con.appendRows("cast_rows", rows)
    check con.execute("SELECT count(*)::BIGINT FROM cast_rows"
      ).scalar(DuckType.BigInt) == rows.len.int64
    check con.execute("SELECT sum(id)::BIGINT FROM cast_rows"
      ).scalar(DuckType.BigInt) ==
      (rows.len.int64 * (rows.len.int64 - 1)) div 2
    check con.execute("SELECT name FROM cast_rows WHERE id = 2048"
      ).scalar(DuckType.Varchar) == "cast_2048"

  test "default table column falls back to the row path":
    let con = newDatabase().connect()
    con.execute(
      "CREATE TABLE default_cols (id BIGINT, retries INTEGER DEFAULT 7, label VARCHAR)")
    var rows = newSeq[DefaultRow](2049)
    for i in 0 ..< rows.len:
      rows[i] = DefaultRow(id: int64(i), label: "label_" & $i)
    con.appendRows("default_cols", rows)
    check con.execute("SELECT count(*)::BIGINT FROM default_cols"
      ).scalar(DuckType.BigInt) == rows.len.int64
    check con.execute(
      "SELECT count(*)::BIGINT FROM default_cols WHERE retries <> 7"
      ).scalar(DuckType.BigInt) == 0
    check con.execute("SELECT label FROM default_cols WHERE id = 2048"
      ).scalar(DuckType.Varchar) == "label_2048"

  test "sqlDefault Option field falls back to the row path":
    let con = newDatabase().connect()
    con.execute("CREATE TABLE default_fields (id BIGINT, retries INTEGER DEFAULT 7)")
    con.appendRows("default_fields", @[
      DefaultFieldRow(id: 1, retries: some(3'i32)),
      DefaultFieldRow(id: 2, retries: none(int32)),
    ])
    check con.execute("SELECT retries FROM default_fields WHERE id = 1"
      ).scalar(DuckType.Integer) == 3'i32
    check con.execute("SELECT retries FROM default_fields WHERE id = 2"
      ).scalar(DuckType.Integer) == 7'i32

  test "enum dictionary mismatch and decimal width mismatch fall back":
    let con = newDatabase().connect()
    con.execute(
      "CREATE TABLE enum_mismatch (color ENUM('blue','red','green'))")
    con.appendRows("enum_mismatch", @[
      EnumMismatchRow(color: red),
      EnumMismatchRow(color: green),
      EnumMismatchRow(color: blue),
    ])
    check con.execute(
      "SELECT count(*)::BIGINT FROM enum_mismatch WHERE color::VARCHAR = 'red'"
      ).scalar(DuckType.BigInt) == 1
    check con.execute(
      "SELECT count(*)::BIGINT FROM enum_mismatch WHERE color::VARCHAR = 'green'"
      ).scalar(DuckType.BigInt) == 1
    con.execute("CREATE TABLE decimal_mismatch (amount DECIMAL(12,3))")
    con.appendRows("decimal_mismatch", @[
      DecimalMismatchRow(amount: newDecimal("12.34")),
      DecimalMismatchRow(amount: newDecimal("56.78")),
    ])
    check con.execute(
      "SELECT count(*)::BIGINT FROM decimal_mismatch WHERE amount = 12.340::DECIMAL(12,3)"
      ).scalar(DuckType.BigInt) == 1
    check con.execute(
      "SELECT count(*)::BIGINT FROM decimal_mismatch WHERE amount = 56.780::DECIMAL(12,3)"
      ).scalar(DuckType.BigInt) == 1

  test "iterator and producer overloads buffer across chunks":
    let con = newDatabase().connect()
    con.execute("CREATE TABLE iter_rows (id BIGINT, name VARCHAR, score DOUBLE)")
    con.execute("CREATE TABLE prod_rows (id BIGINT, name VARCHAR, score DOUBLE)")
    let total = 2049
    iterator gen(): SmallRow {.closure.} =
      for i in 0 ..< total:
        yield SmallRow(id: int64(i), name: "it_" & $i, score: float64(i))
    con.appendRows("iter_rows", gen)
    proc produce(emit: proc(row: SmallRow) {.closure.}) {.closure.} =
      for i in 0 ..< total:
        emit(SmallRow(id: int64(i), name: "pr_" & $i, score: float64(i)))
    con.appendRows("prod_rows", produce)
    check con.execute("SELECT count(*)::BIGINT FROM iter_rows"
      ).scalar(DuckType.BigInt) == total.int64
    check con.execute("SELECT count(*)::BIGINT FROM prod_rows"
      ).scalar(DuckType.BigInt) == total.int64
    check con.execute("SELECT sum(score)::DOUBLE FROM iter_rows"
      ).scalar(DuckType.Double) == float64(total * (total - 1)) / 2.0
    check con.execute("SELECT name FROM prod_rows WHERE id = 2048"
      ).scalar(DuckType.Varchar) == "pr_2048"

  test "generic objects append":
    let con = newDatabase().connect()
    con.execute("CREATE TABLE pairs (a BIGINT, b VARCHAR)")
    con.appendRows("pairs", @[Pair[int64](a: 1, b: "x"), Pair[int64](a: 2, b: "y")])
    check con.value(string, "SELECT string_agg(a || b, ';' ORDER BY a) FROM pairs") ==
      "1x;2y"

  test "case objects fall back to the row path":
    let con = newDatabase().connect()
    con.execute("CREATE TABLE shapes (id BIGINT, round BOOLEAN, side BIGINT)")
    con.appendRows("shapes", @[Shape(id: 1, round: false, side: 3)])
    check con.value(int64, "SELECT id * 10 + side FROM shapes WHERE NOT round") == 13
