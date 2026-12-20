import nimib, nimibook
import ../cookbook_theme
import nimdrake
import std/[options, os]

nbInit(theme = useCookbook)

nbText: """
# Loading Data Fast

Load rows into an existing table. Start with `appendRows` for Nim data already
in memory or generated on the fly, drop to the manual appender for per-row
control, and use SQL when the data is already a file or a query result. To
create the table first, see
[Tables from Nim Types](../basics/schema_creation.html).
"""

nbText: """
## Insert many rows with appendRows

`appendRows` takes a sequence of objects or tuples and writes each row with a
typed appender. `Option` fields become SQL NULL for `none`.
"""

nbCodeInBlock:
  type Reading = object
    id: int64
    label: string
    value: Option[float64]

  let con = newDatabase().connect()
  con.createTable("reading", Reading)
  con.appendRows("reading", @[
    Reading(id: 1, label: "temp", value: some(21.5)),
    Reading(id: 2, label: "temp", value: none(float64)),
  ])
  con.appendRows("reading", @[(3'i64, "temp", some(22.0))])

  echo con.execute("SELECT * FROM reading ORDER BY id")

nbText: """
Object fields match table columns by name (exact first, then
case-insensitive): a column with no matching field gets its `DEFAULT` (NULL
when none is declared), and an extra object field raises `ValueError` before
any row is inserted. Tuple elements are always matched by position. Typed
rows accept scalar fields — numbers, strings, `BLOB`, `bool`, dates and times,
`TimeInterval`, `Int128`/`UInt128`, `Uuid`, Nim enums and `Option[T]` — and
nested fields too: `seq[T]` becomes a LIST, an object or tuple becomes a
STRUCT, and `Table`/`OrderedTable` becomes a MAP. `DecimalType` writes into a
`DECIMAL` column, and `Option` of any of these writes NULL for `none`.
"""

nbText: """
## Insert rows with nested fields

`createTable` builds the matching columns for `seq`, object and tuple fields.
`appendRows` converts nested values using each target column's type, and
`rows(T)` reads them back. For a MAP field, create the table with
`MAP(K, V)` in SQL.
"""

nbCodeInBlock:
  type Address = object
    city: string
    zip: int32

  type Person = object
    id: int64
    tags: seq[string]
    home: Address

  let con = newDatabase().connect()
  con.createTable("person_nested", Person)
  con.appendRows("person_nested", @[
    Person(id: 1, tags: @["nim", "sql"], home: Address(city: "Paris", zip: 75001)),
    Person(id: 2, tags: @[], home: Address(city: "Rome", zip: 100)),
  ])

  for person in con.execute("SELECT * FROM person_nested ORDER BY id").rows(Person):
    echo person.id, " ", person.tags, " ", person.home.city

nbText: """
Nested values are cast to the column type when possible, so `seq[int64]` can
fill an `INTEGER[]` column. STRUCT fields match the table's column by name
(exact first, then case-insensitive): a missing field is written as NULL and
an extra field raises `ValueError`.
"""

nbText: """
## Insert rows from an iterator

Pass an iterator when rows are generated one at a time and you do not want to
build a sequence first. Any `{.closure.}` iterator that yields tuples or
objects works.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  con.execute("CREATE TABLE item (id BIGINT, name VARCHAR)")

  iterator itemsToInsert(): (int64, string) {.closure.} =
    for i in 1 .. 3:
      yield (int64(i), "item" & $i)

  con.appendRows("item", itemsToInsert)
  echo con.execute("SELECT * FROM item ORDER BY id")

nbText: """
## Insert rows from a producer callback

The callback overload hands you an `emit` proc; call it for each row. Both
this overload and the iterator overload keep one appender open until all rows
are produced, then flush. Wrap them in `con.transaction:` when a failure part
way through must roll back.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  con.execute("CREATE TABLE job (id BIGINT, name VARCHAR)")

  con.appendRows("job", proc(emit: proc(row: (int64, string)) {.closure.}) {.closure.} =
    for i in 1 .. 3:
      emit((int64(i), "job" & $i)))

  echo con.execute("SELECT * FROM job ORDER BY id")

nbText: """
## Insert homogeneous rows in chunks

When every cell has the same Nim type `T`, `seq[seq[T]]` writes numbers
straight into a chunk and crosses the appender once per chunk. It is the
fastest `appendRows` form for numeric tables, and it runs inside a
transaction.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  con.execute("CREATE TABLE point (x DOUBLE, y DOUBLE)")
  con.appendRows("point", @[
    @[1.0, 2.0],
    @[3.0, 4.0],
    @[5.0, 6.0],
  ])

  echo "sum x: ", con.execute("SELECT sum(x) FROM point").scalar(DuckType.Double)

nbText: """
Every row must have the same column count as the table. Use
`seq[seq[Option[T]]]` when cells can be NULL. A width mismatch raises
`ValueError` and rolls back the transaction.
"""

nbText: """
## Use the appender for full control

`newAppender` gives you a row-by-row writer: call `append` for each column,
`endRow` to finish the row, and `close` (or `flush`) when done. The appender is
single-use, move-only, and must not outlive its connection.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  con.execute("CREATE TABLE log (id BIGINT, message VARCHAR)")

  var appender = con.newAppender("log")
  for i in 1 .. 3:
    appender.append(int64(i))
    appender.append("event " & $i)
    appender.endRow()
  appender.close()

  echo con.execute("SELECT * FROM log ORDER BY id")

nbText: """
## Close the appender automatically with withAppender

`con.withAppender("table", app):` opens the appender, binds it to `app`, runs
the block, and always closes (flushes) it afterwards. If the block raises, the
appender is still closed and the original exception is re-raised. `close`
flushes rows appended before the error, so wrap the block in
`con.transaction:` when a partial batch must roll back.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  con.execute("CREATE TABLE log (id BIGINT, message VARCHAR)")

  con.withAppender("log", app):
    for i in 1 .. 3:
      app.append(int64(i))
      app.append("event " & $i)
      app.endRow()

  echo con.execute("SELECT * FROM log ORDER BY id")

nbText: """
`append` has typed overloads for every supported Nim scalar, including enums,
dates and times, intervals, `DecimalType`, `Int128`, `UInt128` and `Uuid`, plus
`append(Option[T])` for nullable cells. `append(DecimalType)` sends the decimal
text and DuckDB casts it to the column, rounding to a `DECIMAL` scale.
`append()` with no argument writes the column default. `close` flushes the
buffered rows and closes the appender; `flush` commits without closing.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  con.execute("CREATE TABLE price (id BIGINT, amount DECIMAL(10, 2))")

  var appender = con.newAppender("price")
  appender.append(1'i64)
  appender.append(newDecimal("12.345"))   # rounded to 12.35
  appender.endRow()
  appender.close()

  echo con.execute("SELECT * FROM price")

nbText: """
## Insert default values and catch column mismatches

Every column must be appended before `endRow`. A missing column raises
`OperationError` at `endRow`.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  con.execute("CREATE TABLE setting (id INTEGER, retries INTEGER DEFAULT 3)")

  var appender = con.newAppender("setting")
  appender.append(1'i32)
  appender.append()        # DEFAULT 3
  appender.endRow()
  appender.close()
  echo con.execute("SELECT * FROM setting")

  con.execute("CREATE TABLE strict (a INTEGER, b INTEGER)")
  var bad = con.newAppender("strict")
  bad.append(1'i32)        # column b is missing
  try:
    bad.endRow()
  except OperationError as e:
    echo e.msg

nbText: """
## Copy rows with INSERT INTO ... SELECT

If the data is already in DuckDB, let SQL copy or transform it.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  con.execute("""
    CREATE TABLE source AS
    SELECT i AS id, 'n' || i AS name FROM range(1, 4) AS t(i)
  """)
  con.execute("CREATE TABLE target (id BIGINT, name VARCHAR)")
  con.execute("""
    INSERT INTO target SELECT id, name FROM source WHERE id >= 2
  """)

  echo con.execute("SELECT * FROM target ORDER BY id")

nbText: """
`CREATE TABLE target AS SELECT ...` builds the table and fills it in one step.
Use `INSERT INTO ... SELECT` when the target already exists.
"""

nbText: """
## Load CSV and Parquet files

`COPY` loads a file into an existing table; `read_csv_auto` and `read_parquet`
query files directly. See [Running Queries](../basics/query_execution.html)
for other file options.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  let path = getTempDir() / "nimdrake_bulk_insert.csv"
  writeFile(path, "id,name\n10,Ann\n11,Ben\n")

  con.execute("CREATE TABLE person (id BIGINT, name VARCHAR)")
  con.execute("COPY person FROM '" & path & "' (HEADER)")
  echo con.execute("SELECT * FROM person ORDER BY id")

  echo con.execute("SELECT * FROM read_csv_auto('" & path & "') ORDER BY id")
  removeFile(path)

nbText: """
## Choose a loading method

| I have... | Use |
| --- | --- |
| A `seq` of objects or tuples | `con.appendRows("t", rows)` |
| Rows generated by an iterator | `con.appendRows("t", iterator)` |
| Rows generated by a callback | `con.appendRows("t", proc(emit: ...))` |
| Flat rows of one Nim type, large numeric data | `con.appendRows("t", seq[seq[T]])` |
| `NimValue` rows with nested values | `con.appendRows("t", seq[seq[NimValue]])` |
| Per-row logic, defaults, manual chunk building | `con.withAppender("t", app):` or `newAppender` + `append` / `endRow` / `close` |
| Data already in DuckDB | `INSERT INTO ... SELECT` or `CREATE TABLE ... AS SELECT` |
| CSV or Parquet files | `COPY ... FROM`, `read_csv_auto`, `read_parquet` |

When in doubt, start with `appendRows`.
"""

nbSave
