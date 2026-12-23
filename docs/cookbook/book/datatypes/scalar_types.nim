import nimib, nimibook
import ../cookbook_theme
import nimdrake
import std/[options, times, json]

nbInit(theme = useCookbook)

nbText: """
# Dates, Decimals and Other Values

How DuckDB scalar types map to Nim, with a small recipe for binding and
reading each less-common type. For rows with several fields, combine these
types with [Objects and Rows](struct_mapping.html).
"""

nbText: """
## Type mapping

| DuckDB type | Nim type | Notes |
| --- | --- | --- |
| `BOOLEAN` | `bool` | |
| `TINYINT`, `SMALLINT`, `INTEGER`, `BIGINT` | `int8`, `int16`, `int32`, `int64` | `int` binds as `BIGINT` |
| `UTINYINT`, `USMALLINT`, `UINTEGER`, `UBIGINT` | `uint8`, `uint16`, `uint32`, `uint64` | `uint` binds as `UBIGINT` |
| `FLOAT`, `DOUBLE` | `float32`, `float64` | |
| `VARCHAR`, `JSON` | `string` | JSON columns report as `Varchar`; parse with `std/json` |
| `BLOB` | `seq[byte]` | |
| `HUGEINT`, `UHUGEINT` | `Int128`, `UInt128` | from `nint128` |
| `DECIMAL(w, s)` | `DecimalType` | object field, `scalar` or `bindAs`; see below |
| `TIMESTAMP` | `Timestamp` (distinct `DateTime`) | binding a `DateTime` writes `TIMESTAMP` |
| `DATE`, `TIMESTAMP_S`, `TIMESTAMP_MS`, `TIMESTAMP_NS` | `DateTime` | read as UTC; a date is midnight UTC |
| `TIME` | `Time` | |
| `TIMETZ`, `TIMESTAMPTZ` | `ZonedTime` | |
| `TIMESTAMPTZ_NS` | `ZonedTime` | DuckDB 2.x only; keeps nanoseconds |
| `INTERVAL` | `TimeInterval` | |
| `ENUM` | Nim `enum` via `rows(T)` | raw index is `uint` via `bindAs(DuckType.Enum)` |
| `LIST`, `STRUCT`, `MAP`, `ARRAY`, `UNION` | `seq`, object, table, ... | see [Lists, Structs and Maps](complex_types.html) |
| any nullable column | `Option[T]` | `none` binds NULL and reads NULL |

`TimeInterval`, `Time`, `ZonedTime` and `DateTime` come from `std/times`.
`Int128`, `UInt128`, `Uuid` and `DecimalType` are re-exported by NimDrake.
"""

nbText: """
## Bind and read dates and timestamps

Bind a `DateTime` as a parameter and read it back through a `DateTime` field.
Use `zone = utc()` for values that should not depend on the machine's
timezone.
"""

nbCodeInBlock:
  type Event = object
    name: string
    createdAt: DateTime

  let con = newDatabase().connect()
  let stamp = dateTime(2024, mJan, 15, 10, 30, 0, zone = utc())
  let event = con.execute(
    "SELECT 'deploy' AS name, ?::TIMESTAMP AS createdAt", (stamp,)
  ).toSeq(Event)[0]

  echo event.name, " at ", event.createdAt.format("yyyy-MM-dd HH:mm:ss")

nbText: """
`DateTime` fields also read `DATE`, `TIMESTAMP_S`, `TIMESTAMP_MS` and
`TIMESTAMP_NS` columns; a `DATE` becomes midnight UTC. Binding converts the
value to a UTC instant: a local-zone `DateTime` at 10:30 UTC+2 is stored as
08:30 UTC, and reads always return a UTC `DateTime`. Use
`scalar(DuckType.Timestamp)` when you want the distinct `Timestamp` type.
"""

nbText: """
## Work with intervals

`INTERVAL` values map to `TimeInterval`. Bind one as a parameter or read it
through a `TimeInterval` field.
"""

nbCodeInBlock:
  type Task = object
    name: string
    wait: TimeInterval

  let con = newDatabase().connect()
  let wait = initTimeInterval(years = 1, days = 2)
  let task = con.execute(
    "SELECT 'backup' AS name, ?::INTERVAL AS wait", (wait,)
  ).toSeq(Task)[0]

  echo task.name, " waits ", task.wait
  echo "days part: ", task.wait.days

nbText: """
## Read and write decimals

Use `DecimalType` for `DECIMAL(w, s)` values. The simplest way to read a
decimal column is a `DecimalType` field in an object passed to `toSeq(T)` or
`rows(T)`; any width and scale is accepted. You can also bind a `DecimalType`
parameter and read a single value with `scalar(DuckType.Decimal)` or a whole
column with `bindAs(DuckType.Decimal)`.
"""

nbCodeInBlock:
  type Item = object
    name: string
    price: DecimalType

  let con = newDatabase().connect()
  for item in con.execute("""
    SELECT 'book' AS name, 12.345::DECIMAL(10, 2) AS price
  """).rows(Item):
    echo item.name, " costs ", item.price

  let price = newDecimal("12.345")
  let rounded = con.execute(
    "SELECT ?::DECIMAL(10, 2) AS price", (price,)
  ).scalar(DuckType.Decimal)

  echo rounded
  echo con.execute("SELECT 12345.67::DECIMAL(10, 2)").scalar(DuckType.Decimal)

nbText: """
`bindVal` sends the decimal as text and DuckDB converts it to the parameter's
type, so give the parameter a decimal context with a cast or a column. DuckDB
rounds values to the column scale: `12.345` bound to `DECIMAL(10, 2)` becomes
`12.35`.
"""

nbText: """
Decimals can be appended too: `appendRows` accepts `DecimalType` fields, and
`appender.append(decimal)` writes the decimal text for DuckDB to cast and round
to the column type.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  con.execute("CREATE TABLE price_rows (id BIGINT, amount DECIMAL(10, 2))")

  con.appendRows("price_rows", @[
    (1'i64, newDecimal("12.345")),          # stored as 12.35
  ])

  var appender = con.newAppender("price_rows")
  appender.append(2'i64)
  appender.append(newDecimal("-0.555"))     # stored as -0.56
  appender.endRow()
  appender.close()

  echo con.execute("SELECT id, amount FROM price_rows ORDER BY id")

nbText: """
## Store 128-bit integers

`HUGEINT` maps to `Int128` and `UHUGEINT` maps to `UInt128` from `nint128`.
Both bind as parameters and read back from rows.
"""

nbCodeInBlock:
  type Count = object
    total: Int128

  let con = newDatabase().connect()
  let big = i128("12345678901234567890")
  let count = con.execute("SELECT ?::HUGEINT AS total", (big,)).toSeq(Count)[0]

  echo count.total
  let maxU = u128("340282366920938463463374607431768211455")
  echo con.execute("SELECT ?::UHUGEINT", (maxU,)).scalar(DuckType.UHugeInt)

nbText: """
## Bind and read UUIDs

UUID columns map to `Uuid` from `uuid4`. Bind one as a parameter or use a
`Uuid` field in a mapped object. DuckDB stores UUIDs as 128-bit integers and
orders them by their byte representation.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  let id = initUuid("a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11")
  let back = con.execute("SELECT ?::UUID AS id", (id,)).scalar(DuckType.UUID)

  echo back
  echo back == id

nbText: """
## Store and query JSON

Bind a `JsonNode` and DuckDB receives its JSON text. DuckDB reports `JSON`
columns as `Varchar`, so read the text and parse it with `std/json`, or use
DuckDB's JSON functions in SQL.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  let doc = %*{"name": "Ada", "age": 36}
  let text = con.execute("SELECT ?::JSON AS doc", (doc,)).scalar(DuckType.Varchar)

  echo parseJson(text)["name"].getStr
  let name = con.execute(
    "SELECT (?::JSON)->>'$.name' AS name", (doc,)
  ).scalar(DuckType.Varchar)
  echo name

nbText: """
## Read and write BLOBs

`BLOB` columns map to `seq[byte]`. Bind a `seq[byte]` parameter or read it
through a `seq[byte]` field or `scalar(DuckType.Blob)`.
"""

nbCodeInBlock:
  type Payload = object
    name: string
    data: seq[byte]

  let con = newDatabase().connect()
  let bytes = @[byte 0xDE, 0xAD, 0xBE, 0xEF]
  let row = con.execute(
    "SELECT 'bin' AS name, ?::BLOB AS data", (bytes,)
  ).toSeq(Payload)[0]

  echo row.name, " ", row.data

nbText: """
## Use enums from SQL

A Nim enum maps to a DuckDB `ENUM` whose labels are the `$value` of each
member. Create the type with `createType`, then read rows into an enum field.
A plain `scalar(DuckType.Enum)` returns the `uint` dictionary index; cast the
value to `VARCHAR` in SQL to get its label.
"""

nbCodeInBlock:
  type Priority = enum
    low
    normal
    high
  type Task = object
    id: int64
    priority: Priority

  let con = newDatabase().connect()
  discard con.createType(Priority, "priority")
  con.execute("CREATE TABLE task (id BIGINT, priority priority)")
  con.execute("INSERT INTO task VALUES (1, 'normal'), (2, 'high')")

  for task in con.execute("SELECT * FROM task ORDER BY id").rows(Task):
    echo task.id, " ", task.priority

nbText: """
## Bind and read NULL with Option

`Option[T]` works in both directions: `some(value)` binds the value, `none(T)`
binds SQL NULL, and a NULL cell reads back as `none`. See
[Objects and Rows](struct_mapping.html) for missing columns and NULL rules in
object mapping.
"""

nbCodeInBlock:
  type Row = object
    id: int64
    text: Option[string]

  let con = newDatabase().connect()
  let sql = "SELECT ?::BIGINT AS id, ?::VARCHAR AS text"
  let one = con.execute(sql, (1'i64, some("hi"))).toSeq(Row)[0]
  let two = con.execute(sql, (2'i64, none(string))).toSeq(Row)[0]

  echo one.id, " ", one.text.get("-")
  echo two.id, " ", two.text.isNone

nbSave
