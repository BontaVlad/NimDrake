import nimib, nimibook
import ../cookbook_theme
import nimdrake
import std/[options, tables]

nbInit(theme = useCookbook)

nbText: """
# Tables from Nim Types

NimDrake can create a DuckDB table and named types from Nim types, then map
rows straight back into Nim objects. Use this for local schemas and small
applications. Write explicit SQL migrations when changes need versioning,
data conversion, or keys and indexes.

"""

nbText: """
## Round-trip decimals and maps

`DecimalType` fields become `DECIMAL` columns; without a pragma they use
DuckDB's default `DECIMAL(18,3)`. The `duckDecimal(width, scale)` pragma sets
the precision and still applies when the field is wrapped in `seq` or
`Option`. `Table[K, V]` and `OrderedTable[K, V]` fields map to `MAP` columns.

NimDrake has its own `Table` type (random access to results), so write the
standard library one with its module name: `tables.Table[K, V]`.
"""

nbCodeInBlock:
  type Invoice = object
    id: int64
    amount {.duckDecimal(10, 2).}: DecimalType      # DECIMAL(10,2)
    fee: DecimalType                                # no pragma → DECIMAL(18,3)
    rates {.duckDecimal(6, 4).}: seq[DecimalType]   # DECIMAL(6,4)[]
    tags: tables.Table[string, int32]               # MAP(VARCHAR, INTEGER)

  let con = newDatabase().connect()
  con.createTable("invoice", Invoice)
  con.appendRows("invoice", @[
    Invoice(
      id: 1,
      amount: newDecimal("12.34"),
      fee: newDecimal("1.5"),
      rates: @[newDecimal("0.1250"), newDecimal("0.5000")],
      tags: toTable({"rush": 1'i32, "gift": 2'i32}),
    ),
    Invoice(
      id: 2,
      amount: newDecimal("-0.55"),
      fee: newDecimal("2.000"),
      rates: @[newDecimal("0.2500")],
      tags: toTable({"standard": 0'i32}),
    ),
  ])
  for invoice in con.execute("SELECT * FROM invoice ORDER BY id").toSeq(Invoice):
    echo invoice.id, " amount=", invoice.amount, " fee=", invoice.fee,
      " rates=", invoice.rates, " tags=", invoice.tags

  echo con.execute("DESCRIBE invoice")

nbText: """
## Round-trip an object through a table

`createTable` makes one column per object field, in field order. Fill it
with `appendRows`, then read it back with `rows(T)`.
"""

nbCodeInBlock:
  type Account = object
    id: int64
    email: string
    quota: Option[int32]

  let con = newDatabase().connect()
  con.createTable("account", Account)
  con.appendRows("account", @[
    Account(id: 1, email: "ada@example.test", quota: some(10'i32)),
    Account(id: 2, email: "linus@example.test", quota: none(int32)),
  ])

  for account in con.execute("SELECT * FROM account ORDER BY id").rows(Account):
    echo account.id, " ", account.email, " quota=", account.quota.get(-1)

nbText: """
`int32` maps to `INTEGER` and `int64` maps to `BIGINT`; other fixed-width
integers map the same way. `Option[T]` uses the same SQL type as `T` and
allows NULL, but it does not add a `NOT NULL` constraint.

Add keys and column constraints with field pragmas (`primaryKey`, `notNull`,
`unique`, `sqlDefault`, `sqlName`); see the next recipe. `createTable` does
not add indexes, check constraints, or generated columns. Write the DDL
directly when the table needs them.

CAUTION: `orReplace = true` drops the existing table and its data before it
creates the new one. Use `con.createTable("account", Account, orReplace = true)`
only when losing the old rows is acceptable.

## Add keys, constraints, and column names with pragmas

Field pragmas shape the DDL that `createTable` emits and the column names
that struct mapping matches:

- `sqlName("full_name")` gives the column (or nested STRUCT member) a name
  other than the Nim field name; `toSeq` and `rows` look it up by that name.
- `primaryKey` makes one column the primary key; on several fields it becomes
  a composite `PRIMARY KEY (a, b)` table constraint in field order.
- `notNull` and `unique` add those column constraints.
- `sqlDefault("current_timestamp")` adds a `DEFAULT` expression. The text is
  spliced into the DDL as SQL, so pass only constant expressions you trust.
  With `appendRows`, an `Option` field marked `sqlDefault` uses the column
  `DEFAULT` when it is `none`.

Here `createdAt` is an `Option[Timestamp]` left as `none`, so DuckDB fills it
with `current_timestamp`, and inserting a duplicate primary key raises
`OperationError`.
"""

nbCodeInBlock:
  type User = object
    id {.primaryKey.}: int64
    fullName {.sqlName: "full_name".}: string
    email {.notNull, unique.}: string
    createdAt {.sqlDefault: "current_timestamp".}: Option[Timestamp]

  let con = newDatabase().connect()
  con.createTable("user", User)
  echo con.execute("DESCRIBE user")

  con.appendRows("user", @[
    User(id: 1, fullName: "Ada", email: "ada@example.test",
      createdAt: none(Timestamp)),
  ])
  try:
    con.appendRows("user", @[
      User(id: 1, fullName: "Ada Again", email: "ada2@example.test",
        createdAt: none(Timestamp)),
    ])
  except OperationError as e:
    echo e.msg

  for user in con.execute("SELECT * FROM user ORDER BY id").rows(User):
    echo user.id, " ", user.fullName, " ", user.email,
      " created_at set: ", user.createdAt.isSome

nbText: """
## Create a table once at startup

Pass `ifNotExists = true` to `createTable` so a startup path can run every
time without failing when the table already exists. Use
`con.tableExists(name)` and `con.viewExists(name)` to check a connection's
current database; both take an optional `schema` argument (default `"main"`).

`orReplace = true` drops the existing table and its rows first. Do not pass
both flags: `orReplace = true, ifNotExists = true` raises `ValueError`.
"""

nbCodeInBlock:
  type Setting = object
    key {.primaryKey.}: string
    value: string

  let con = newDatabase().connect()
  con.createTable("setting", Setting, ifNotExists = true)
  con.createTable("setting", Setting, ifNotExists = true)
  con.execute("INSERT INTO setting VALUES ('theme', 'dark')")
  echo "table exists: ", con.tableExists("setting")
  echo "view exists: ", con.viewExists("setting")
  echo con.execute("SELECT * FROM setting")

nbText: """
## Map Nim types to SQL types

Use `sqlTypeFor(T)` when you need the SQL type text; objects and tuples
become `STRUCT` types and sequences become `LIST` types. Use
`logicalTypeFor(T)` when an extension callback needs a DuckDB `LogicalType`
handle.
"""

nbCodeInBlock:
  type Point = object
    x: float64
    y: float64

  echo sqlTypeFor(int32)
  echo sqlTypeFor(seq[int64])
  echo sqlTypeFor(Point)
  echo logicalTypeFor(Point).toDuckType

nbText: """
Both procs fail at compile time for unsupported types.

## Create a named enum

`createType` defines a persistent DuckDB type from a Nim enum, using `$value`
as each SQL label. Create it before you use the name in table DDL, and decode
the column into the same Nim enum.
"""

nbCodeInBlock:
  type JobState = enum
    queued
    running
    complete

  type Job = object
    id: int64
    state: JobState

  let con = newDatabase().connect()
  discard con.createType(JobState, "job_state")
  con.execute("CREATE TABLE job (id BIGINT, state job_state)")
  con.execute("INSERT INTO job VALUES (1, 'queued'), (2, 'complete')")

  for job in con.execute("SELECT id, state FROM job ORDER BY id").rows(Job):
    echo job.id, " ", job.state

nbText: """
The declaration order sets the enum ordinal. Reordering a Nim enum can change
decoded values when the database keeps the old label order, so treat a
persistent enum as a migration-managed type.

## Create aliases and unions

`createAliasType` names an alias for a SQL type, and `createUnionType` makes a
DuckDB union. Both take SQL type fragments and splice them into the statement
verbatim; pass only constants that your program controls.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  discard con.createAliasType("order_id", "UBIGINT")
  discard con.createUnionType(
    "measurement", "integer_value INTEGER, text_value VARCHAR")

  con.execute("CREATE TABLE sample (id order_id, value measurement)")
  con.execute("""
    INSERT INTO sample VALUES
      (1, union_value(integer_value := 42)),
      (2, union_value(text_value := 'unknown'))
  """)

  echo con.execute("""
    SELECT id, union_tag(value)::VARCHAR AS value_kind
    FROM sample
    ORDER BY id
  """)

nbText: """
`union_tag` returns an `ENUM`. Cast it to `VARCHAR` when you want the member
name in the output.

## Inspect a table

`newTableDescription` reads column metadata from a connection. Column
positions are zero-based; `columnType(i)` returns a `LogicalType` and
`toDuckType` gives its top-level kind.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  con.execute("""
    CREATE TABLE event (
      id BIGINT,
      payload VARCHAR,
      created_at TIMESTAMP DEFAULT current_timestamp
    )
  """)

  let description = newTableDescription(con, "event")
  for i in 0 ..< description.columnCount:
    echo description.columnName(i), " -> ",
      description.columnType(i).toDuckType,
      " default=", description.columnHasDefault(i)

nbText: """
Pass `schema` and `catalog` when the table is outside the default namespace.
A missing table raises `OperationError`. A table description owns a native
handle, so keep it local to the inspection; do not cache it as a substitute
for a migration version.

To check whether a table or view exists from a connection, call
`con.tableExists(name, schema)` or `con.viewExists(name, schema)` as shown in
the startup recipe above. The `Catalog` overloads in `catalog.nim` (such as
`tableExists(catalog, schema, name)`) only work inside a table-function bind
callback.

## Quote dynamic identifiers

Bound parameters represent values, not table or column names. Use
`quoteIdent` when trusted application logic picks an identifier at run time.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  let tableName = "daily report"
  con.execute("CREATE TABLE " & quoteIdent(tableName) & " (value INTEGER)")
  con.execute("INSERT INTO " & quoteIdent(tableName) & " VALUES (7)")
  echo con.execute("SELECT value FROM " & quoteIdent(tableName))

nbText: """
`quoteIdent` only prevents identifier syntax from changing the statement; it
does not grant permission to read or write the object. Use parameters for
values, and an allowlist plus `quoteIdent` for identifiers.

## Keep related DDL atomic

DuckDB supports transactional DDL. Put related type and table changes in a
`transaction` block so an exception rolls back the whole group. See
[Transactions](transactions.html) for more.
"""

nbCodeInBlock:
  type Priority = enum
    low
    high

  let con = newDatabase().connect()
  con.transaction:
    discard con.createType(Priority, "priority")
    con.execute("""
      CREATE TABLE task (
        id BIGINT PRIMARY KEY,
        priority priority NOT NULL
      )
    """)

  echo newTableDescription(con, "task").columnCount

nbSave
