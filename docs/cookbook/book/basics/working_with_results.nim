import nimib, nimibook
import ../cookbook_theme
import nimdrake
import std/[options, json]

nbInit(theme = useCookbook)

nbText: """
# Reading Results

Every `execute` call returns a `QResult`. This chapter shows how to print it,
query straight into Nim values, map rows to Nim objects, and read a column or
a whole result directly. Start with the first recipes; the later ones are for
large results and tight loops.

## Print a result

For a quick look, `echo` a result. It prints the column names and rows as a
table.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  echo con.execute("SELECT 1 AS id, 'hello' AS msg")

nbText: """
## Query straight into objects

`all(T, sql)` runs the query and decodes every row into your object `T`. Pass
query arguments (a tuple or object) after the SQL. With `$name` placeholders
the tuple or object fields bind by name, so order does not matter.
"""

nbCodeInBlock:
  type Person = object
    id: int64
    name: string
    note: Option[string]

  let con = newDatabase().connect()
  con.execute("CREATE TABLE person (id BIGINT, name VARCHAR, note VARCHAR)")
  con.execute("""
    INSERT INTO person VALUES (1, 'ada', 'admin'), (2, 'linus', NULL)
  """)

  for p in con.all(Person, "SELECT * FROM person ORDER BY id"):
    echo p.id, " ", p.name, " note=", p.note.get("-")

  let filtered = con.all(Person,
    "SELECT * FROM person WHERE id >= $minId ORDER BY id", (minId: 2'i64,))
  echo filtered.len, " filtered: ", filtered[0].name

nbText: """
## Get one row

`one(T, sql)` returns `some(row)` when the query returns one row and
`none(T)` when it returns nothing. More than one row raises `ValueError`.
"""

nbCodeInBlock:
  type Person = object
    id: int64
    name: string
    note: Option[string]

  let con = newDatabase().connect()
  con.execute("CREATE TABLE person (id BIGINT, name VARCHAR, note VARCHAR)")
  con.execute("INSERT INTO person VALUES (1, 'ada', 'admin'), (2, 'linus', NULL)")

  let found = con.one(Person, "SELECT * FROM person WHERE id = $id", (id: 2'i64,))
  echo found.isSome, " ", found.get.name

  echo con.one(Person, "SELECT * FROM person WHERE id = 99").isNone

nbText: """
## Get one value

`value(T, sql)` expects exactly one row and one column and returns it as a
scalar Nim value: `int64`, `int32`, `int`, `float64`, `string`, `bool`,
`DateTime`, `DecimalType`, `Uuid`, and so on. The column's DuckDB kind must
match `T`. A NULL raises `ValueError` unless `T` is `Option[U]`.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  con.execute("CREATE TABLE person (id BIGINT, name VARCHAR)")
  con.execute("INSERT INTO person VALUES (1, 'ada'), (2, 'linus')")

  echo con.value(int64, "SELECT count(*) FROM person")
  echo con.value(string, "SELECT name FROM person WHERE id = ?", (1'i64,))
  let missing = con.value(Option[string], "SELECT NULL::VARCHAR")
  echo missing.isNone

nbText: """
## Stream straight into objects

`stream(T, sql)` prepares the query, streams the result chunk by chunk, and
yields each row as `T`. Memory stays bounded on large results, and the
connection stays busy until the loop ends.
"""

nbCodeInBlock:
  type Person = object
    id: int64
    name: string
    note: Option[string]

  let con = newDatabase().connect()
  con.execute("CREATE TABLE person (id BIGINT, name VARCHAR, note VARCHAR)")
  con.execute("INSERT INTO person VALUES (1, 'ada', 'admin'), (2, 'linus', NULL)")

  for p in con.stream(Person, "SELECT * FROM person ORDER BY id"):
    echo p.id, " ", p.name

nbText: """
## Show, JSON and CSV

`show(result, maxRows = 20)` prints a table preview (a blank row marks rows
left out). `toJson` turns the result into an array of objects, and `toCsv`
formats it as RFC 4180 CSV with NULLs as empty fields.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  let r = con.execute("""
    SELECT 1 AS id, 'ada' AS name, [1, 2] AS tags
    UNION ALL SELECT 2, 'linus', [3]
    ORDER BY id
  """)

  echo r.show(maxRows = 1)
  echo r.toJson()
  echo r.toCsv(header = false)

nbText: """
## Get a single cell

`scalar` returns the first cell of the result as a `NimValue`. Pass a
`DuckType` to get a typed Nim value instead.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  echo con.execute("SELECT 42::BIGINT").scalar(DuckType.BigInt)
  echo con.execute("SELECT 'hello'").scalar(DuckType.Varchar)
  echo con.execute("SELECT 42").scalar()   # NimValue

nbText: """
`scalar` reads column 0 of row 0. The typed overload requires the column to
have the requested `DuckType`.

## Count rows and inspect columns

A materialized result knows its row count with `len`. `columns`,
`columnName`, and `columnKind` describe the result schema.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  let r = con.execute("""
    SELECT 42::INTEGER AS id, 'hi'::VARCHAR AS msg, 1.5::DOUBLE AS ratio
  """)

  echo "rows: ", r.len
  for col in r.columns:
    echo col.name, " -> ", col.kind
  echo r.columnName(1), " is ", r.columnKind(1)

nbText: """
`len` works on materialized results only. A streaming result does not know
its row count until you finish reading it.

## Read rows as objects

`rows(T)` decodes each row into an object without building a sequence.
`toSeq(T)` collects all rows into `seq[T]`. Column names match field names
ignoring case; use `Option[T]` for fields that can be NULL. See
[Objects and Rows](../datatypes/struct_mapping.html) for nested structs,
lists, and enums.
"""

nbCodeInBlock:
  type User = object
    id: int64
    name: string
    note: Option[string]

  let con = newDatabase().connect()
  con.execute("CREATE TABLE user (id BIGINT, name VARCHAR, note VARCHAR)")
  con.execute("""
    INSERT INTO user VALUES (1, 'ada', 'admin'), (2, 'linus', NULL)
  """)

  let result = con.execute("SELECT * FROM user ORDER BY id")
  for user in result.rows(User):
    echo user.id, " ", user.name, " note=", user.note.get("-")

  let users = con.execute("SELECT * FROM user ORDER BY id").toSeq(User)
  echo users.len, " users, first: ", users[0].name

nbText: """
## Read a whole column

`chunk["name"]` (or `chunk.vector(i)` by index) gives a column view. Call
`bindAs` with the column's `DuckType`, then `toSeq` to copy the values into
a Nim sequence. `bindAs` itself is zero-copy; it only reads DuckDB's buffer.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  let r = con.execute("""
    SELECT i AS id, 'row' || i::VARCHAR AS label
    FROM range(1, 4) AS t(i)
    ORDER BY i
  """)

  for chunk in r:
    let ids = chunk.vector(0).bindAs(DuckType.BigInt).toSeq
    let labels = chunk["label"].bindAs(DuckType.Varchar).toSeq
    echo ids
    echo labels

nbText: """
## Handle NULL values

Reading a NULL through `[]` or `toSeq` gives Nim's default value for the
type. Check `valid(i)` first, or use `toSeqOpt` / `itemsOpt` to keep NULLs as
`Option[T]`.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  let r = con.execute("""
    SELECT x::BIGINT AS x
    FROM (VALUES (1), (NULL), (3)) AS t(x)
    ORDER BY x NULLS LAST
  """)

  for chunk in r:
    let v = chunk.vector(0).bindAs(DuckType.BigInt)
    for i in 0 ..< chunk.len:
      echo i, ": valid=", v.valid(i), " value=",
        (if v.valid(i): $v[i] else: "NULL")
    echo "toSeqOpt: ", v.toSeqOpt
    for item in v.itemsOpt:
      echo item

nbText: """
## Stream chunks one at a time

`executeStreaming` pulls chunks from DuckDB as you iterate, so memory stays
bounded on large results. For each chunk, bind the columns you need.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  let stmt = con.newStatement("SELECT i FROM range(100_000) AS t(i)")

  var rows = 0
  for chunk in con.executeStreaming(stmt):
    rows += chunk.vector(0).bindAs(DuckType.BigInt).len
  echo "rows: ", rows

nbText: """
A streaming result supports one sequential pass and keeps the connection busy
until iteration ends. Finish the loop before running another query on the
same connection, or use another connection. For pausing and cancelling, see
[Long-Running Queries](../advanced/long_running_queries.html).

## Materialize a streaming result

`materialize` drains a streaming result into a materialized one. Use it when
you want `len`, repeated prints, or random access after streaming. It takes
ownership of the stream and frees the connection when it finishes.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  let stmt = con.newStatement("SELECT i FROM range(3) AS t(i)")
  let result = con.executeStreaming(stmt).materialize()

  echo result.len
  echo result

nbText: """
## Access rows by position

`initTable` wraps a materialized result for random access across chunks.
`bindAs` on the table gives a column you can index by global row number.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  let r = con.execute("SELECT i FROM range(5000) AS t(i)")
  let table = initTable(r)

  let col = table.bindAs("i", DuckType.BigInt)
  echo table.len, ": ", col[0], " ... ", col[4999]

nbText: """
## Put it together: a small report

This example combines several APIs: a prepared statement with a parameter,
streaming execution, and `rows(T)` to decode each row into an object with a
nullable field.
"""

nbCodeInBlock:
  type Reading = object
    sensor: string
    reading: float64
    note: Option[string]

  let con = newDatabase().connect()
  con.execute("CREATE TABLE measurement (sensor VARCHAR, reading DOUBLE, note VARCHAR)")
  con.execute("""
    INSERT INTO measurement VALUES
      ('north', 20.5, 'ok'), ('north', 21.0, 'ok'),
      ('south', 19.0, 'sample'), ('south', 22.0, NULL)
  """)

  let stmt = con.newStatement("""
    SELECT sensor, reading, NULLIF(note, 'sample') AS note
    FROM measurement WHERE reading >= ? ORDER BY sensor, reading
  """)

  var rows = 0
  var total = 0.0
  for r in con.executeStreaming(stmt, (20.0,)).rows(Reading):
    inc rows
    total += r.reading
    echo r.sensor, " ", r.reading, " note=", r.note.get("-")
  echo "rows: ", rows, " total: ", total

nbText: """
## Which reader should I use?

| I want to... | Use |
| --- | --- |
| Print a result or debug a query | `echo result` or `result.show(maxRows = 5)` |
| Query rows as objects in one call | `con.all(T, sql)` |
| At most one row as an object | `con.one(T, sql)` |
| Exactly one scalar value | `con.value(T, sql)` |
| Stream rows as objects in bounded memory | `con.stream(T, sql)` |
| Export a result | `result.toJson()` or `result.toCsv()` |
| First cell as a `NimValue` or typed value | `result.scalar(DuckType.BigInt)` |
| Map rows to Nim objects from a `QResult` | `result.rows(T)` or `result.toSeq(T)` |
| Read one column as a Nim seq | `chunk["col"].bindAs(DuckType.X).toSeq` |
| Keep NULLs as `Option` | `toSeqOpt` or `itemsOpt` |
| Process a huge result in bounded memory | `executeStreaming` |
| Look up rows by position later | `initTable(result)` |
"""

nbSave
