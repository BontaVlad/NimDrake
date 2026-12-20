import nimib, nimibook
import ../cookbook_theme
import nimdrake
import std/options

nbInit(theme = useCookbook)

nbText: """
# Query Nim Data with SQL

`con.register` exposes a NimDrake result or your own Nim data as a DuckDB view,
so SQL can filter, join, and aggregate data that already lives in memory.
Registration creates a view backed by DuckDB's `nim_tbl_scan` table function.
"""

nbText: """
## Register a seq of objects

The shortest path is to register a `seq` of Nim objects. Each field becomes a
column, in declaration order, and an `Option[T]` field becomes a nullable
column. The view is named `name = "..."` (or after the variable when `name` is
omitted).
"""

nbCode:
  type Person = object
    id: int64
    name: string
    age: Option[int32]

nbCodeInBlock:
  let people = @[
    Person(id: 1, name: "Ada", age: some(36'i32)),
    Person(id: 2, name: "Linus", age: none(int32)),
    Person(id: 3, name: "Grace", age: some(45'i32)),
  ]

  let con = newDatabase().connect()
  con.register(people, name = "people")

  echo con.execute("""
    SELECT name, age
    FROM people
    WHERE age IS NULL OR age >= 40
    ORDER BY id
  """)

nbText: """
`register` copies the sequence into a snapshot: later changes to `people` are
not visible in SQL until you call `register` again. Scalar fields, `Option`,
enums, dates and times, `DecimalType`, `Uuid`, and `seq[byte]` are supported.
Nested `seq`, object, tuple, and `Table` fields are rejected at compile time;
use a custom `TableSource` for those.
"""

nbText: """
## Register a materialized result

Call `register` with a materialized `QResult`. Give the view a name with
`name = "..."`, or give the source a simple variable name and let the macro use
it.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  let source = con.execute("""
    SELECT * FROM (VALUES
      (1::BIGINT, 'north', 20.5::DOUBLE),
      (2::BIGINT, 'south', 18.0::DOUBLE),
      (3::BIGINT, 'north', 22.0::DOUBLE)
    ) AS t(id, region, reading)
  """)

  con.register(source, name = "sensor_reading")

  echo con.execute("""
    SELECT region, avg(reading) AS mean_reading
    FROM sensor_reading
    GROUP BY region
    ORDER BY region
  """)

nbText: """
`register` takes ownership of the source; treat the source variable as moved
after the call and query the view instead. The registered result is a
snapshot: later changes to the original tables do not change the view.
"""

nbText: """
## See that a registered result is a snapshot

Registration stores the result chunks, not the SQL that produced them.
Re-running the view replays those chunks.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  con.execute("CREATE TABLE source_event (id BIGINT)")
  con.execute("INSERT INTO source_event VALUES (1), (2)")

  let firstRead = con.execute("SELECT id FROM source_event ORDER BY id")
  con.register(firstRead, name = "event_snapshot")

  con.execute("INSERT INTO source_event VALUES (3)")

  echo "table rows: ", con.execute(
    "SELECT count(*)::BIGINT FROM source_event").scalar(DuckType.BigInt)
  echo "snapshot rows: ", con.execute(
    "SELECT count(*)::BIGINT FROM event_snapshot").scalar(DuckType.BigInt)

nbText: """
Register the new result again when the view needs a new snapshot; a second
registration with the same name replaces the view source. Use a normal SQL
view when the data must stay live inside DuckDB, or a custom `TableSource`
when DuckDB must read live data owned by Nim.
"""

nbText: """
## Register a streaming result

`register` accepts a streaming result, but it materializes the complete stream
during registration. The view is then a reusable snapshot, not a live stream.
Use a separate connection for the source query and the registration to avoid
running another operation on a connection with an active stream.
"""

nbCodeInBlock:
  let db = newDatabase()
  let sourceCon = db.connect()
  let queryCon = db.connect()

  let statement = sourceCon.newStatement("""
    SELECT i, i * i AS square
    FROM range(5) AS t(i)
  """)
  var stream = sourceCon.executeStreaming(statement)

  queryCon.register(move(stream), name = "square_snapshot")
  echo queryCon.execute("SELECT * FROM square_snapshot ORDER BY i")

nbText: """
Do not register an unbounded stream: registration cannot finish until the
source stream finishes. Materialize the result yourself first when you need a
visible allocation boundary.
"""

nbText: """
## Know the supported column types

Registered scans support scalar, temporal, decimal, enum, UUID, bit, blob, and
large-integer columns. Nested `LIST`, `MAP`, `STRUCT`, `ARRAY`, and `UNION`
columns are not supported; flatten them into supported columns before
registration.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  let flattened = con.execute("""
    SELECT item.id AS id, item.label AS label
    FROM (SELECT {'id': 7::BIGINT, 'label': 'ready'} AS item)
  """)
  con.register(flattened, name = "flat_item")
  echo con.execute("SELECT id, label FROM flat_item")

nbText: """
The failure appears when DuckDB binds the registered view. Check
`TableScanSupportedKinds` if a generic adapter must reject unsupported schemas
before registration.
"""

nbText: """
## Wrap your own Nim data as a TableSource

A custom source provides three procedures:

* `columns(source)` returns the result schema;
* `cardinality(source)` returns a row-count estimate;
* `newFiller(source)` returns a fresh chunk-filling closure.

The source below keeps data in two Nim sequences. Each scan creates a new
cursor because `newFiller` returns a new closure.
"""

nbCode:
  type PeopleSource = ref object
    ids: seq[int64]
    names: seq[string]

  proc columns(source: PeopleSource): seq[Column] =
    @[
      newColumn("id", newLogicalType(DuckType.BigInt), idx = 0),
      newColumn("name", newLogicalType(DuckType.Varchar), idx = 1),
    ]

  proc cardinality(source: PeopleSource): Cardinality =
    knownCardinality(source.ids.len)

  proc newFiller(source: PeopleSource): FillFn =
    doAssert source.ids.len == source.names.len
    var cursor = 0

    result = proc(chunk: duckdb_data_chunk): int {.closure, gcsafe.} =
      if cursor >= source.ids.len:
        return 0

      let rowCount = min(source.ids.len - cursor, VECTOR_SIZE)
      var idOutput = initVector[DuckType.BigInt](
        duckdb_data_chunk_get_vector(chunk, 0), rowCount)
      var nameOutput = initVector[DuckType.Varchar](
        duckdb_data_chunk_get_vector(chunk, 1), rowCount)

      for row in 0 ..< rowCount:
        idOutput[row] = source.ids[cursor + row]
        nameOutput[row] = source.names[cursor + row]

      cursor += rowCount
      rowCount

nbText: """
Define these procedures at module scope: the `TableSource` generic resolves
them when `register` is instantiated. Now create a source and query it.
"""

nbCodeInBlock:
  let people = PeopleSource(
    ids: @[1'i64, 2'i64, 3'i64],
    names: @["Ada", "Linus", "Grace"],
  )

  let con = newDatabase().connect()
  con.register(people, name = "nim_people")
  echo con.execute("""
    SELECT id, upper(name) AS name
    FROM nim_people
    WHERE id >= 2
    ORDER BY id
  """)

nbText: """
The filler must write no more than `VECTOR_SIZE` rows and return the count it
wrote, or `0` when the scan is done. Create the cursor inside `newFiller`; a
cursor stored on the source breaks repeated and concurrent scans. The filler
runs on a DuckDB worker thread, so its captured state must be thread-safe and
must not touch thread-local application state.
"""

nbText: """
## Keep schema and data stable

DuckDB reads the schema and cardinality during registration and calls
`newFiller` for each later scan. Treat the source as immutable after
registration, or register it again after its schema or row count changes.

The generic `TableSource` adapter fills the complete source schema even when a
query selects fewer columns. For wide sources, implement a table function
directly (see [User-Defined Functions](user_defined_functions.html)) when you
need projection pushdown.
"""

nbText: """
## Choose a path

| Requirement | Use |
| --- | --- |
| Query a `seq` of Nim objects | Register the `seq` (snapshot copy) |
| Reuse a finite query result | Register a materialized `QResult` |
| Convert a finite stream into a reusable view | Register a streaming `QResult` (materialized eagerly) |
| Read live Nim-owned data or nested fields | Implement a custom `TableSource` |
| Accept SQL arguments | Register a table function |
| Persist data after the process exits | Insert into a DuckDB table |

A registered source exists only while its database exists. It does not make
Nim data persistent, even when the database itself is a file.
"""

nbSave
