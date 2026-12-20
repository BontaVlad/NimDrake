import nimib, nimibook
import ../cookbook_theme
import nimdrake
import std/[options, tables, times]

nbInit(theme = useCookbook)

nbText: """
# Objects and Rows

Read query results and DuckDB `STRUCT` values into Nim objects. NimDrake
matches columns to fields by name, so rows with a known shape come back as
typed values without manual column reads.
"""

nbText: """
## Read rows as objects

Call `toSeq(T)` on a materialized result to decode every row into `T`. Column
names match object field names without regard to letter case, and extra
columns are ignored.
"""

nbCodeInBlock:
  type User = object
    name: string
    age: int64

  let con = newDatabase().connect()
  let users = con.execute("""
    SELECT * FROM (VALUES ('Ada', 36::BIGINT, 'x'), ('Linus', 55::BIGINT, 'y'))
      AS t(NAME, age, extra)
  """).toSeq(User)

  for user in users:
    echo user.name, " is ", user.age

nbText: """
## Match a renamed column with sqlName

The `sqlName` pragma tells struct mapping which column to read for a field;
`createTable` emits the same name for the column. It works for top-level
columns and for nested STRUCT members, and the lookup still falls back to a
case-insensitive match.
"""

nbCodeInBlock:
  type Person = object
    fullName {.sqlName: "full_name".}: string
    homeCity {.sqlName: "home_city".}: string

  let con = newDatabase().connect()
  con.createTable("person", Person)
  con.execute("INSERT INTO person VALUES ('Ada', 'London')")
  for person in con.execute(
      "SELECT full_name, home_city FROM person").rows(Person):
    echo person.fullName, " ", person.homeCity

nbText: """
## Read rows as tuples

When you only need a few columns in order, decode rows into a tuple instead
of an object. Tuple elements match result columns by position, and the column
count must equal the tuple's arity (otherwise `ValueError`). Elements decode
like object fields, so `Option`, `seq`, nested objects, `DecimalType`, and
`Table` all work.
"""

nbCodeInBlock:
  type Address = object
    city: string
  type PersonRow = tuple[id: int64, nick: Option[string]]

  let con = newDatabase().connect()
  for (id, name) in con.execute("""
    SELECT 1::BIGINT AS id, 'Ada' AS name
    UNION ALL
    SELECT 2::BIGINT, 'Linus'
    ORDER BY id
  """).rows((int64, string)):
    echo id, " ", name

  let full = con.execute("""
    SELECT 3::BIGINT AS id, {'city': 'Paris'} AS address,
      12.50::DECIMAL(10, 2) AS price
  """).toSeq((int64, Address, DecimalType))
  echo full[0][0], " ", full[0][1].city, " ", full[0][2]

  let named = con.execute("SELECT 4::BIGINT, NULL::VARCHAR").toSeq(PersonRow)
  echo named[0].id, " nickname present: ", named[0].nick.isSome

nbText: """
## Iterate over rows lazily

`rows(T)` decodes one row at a time instead of building a sequence. It works
on materialized and streaming results.
"""

nbCodeInBlock:
  type User = object
    name: string
    age: int64

  let con = newDatabase().connect()
  let stmt = con.newStatement("""
    SELECT * FROM (VALUES ('Ada', 36::BIGINT), ('Linus', 55::BIGINT))
      AS t(name, age)
  """)

  var total = 0'i64
  for user in con.executeStreaming(stmt).rows(User):
    echo user.name
    total += user.age
  echo "total age: ", total

nbText: """
## Store objects and read them back

`createTable` builds a table from an object type and `appendRows` inserts
objects directly. Reading the same type back completes the round trip. See
[Tables from Nim Types](../basics/schema_creation.html) for schema options.
"""

nbCodeInBlock:
  type Trip = object
    id: int64
    city: string
    km: float64
    note: Option[string]

  let con = newDatabase().connect()
  con.createTable("trip", Trip)
  con.appendRows("trip", @[
    Trip(id: 1, city: "Oslo", km: 12.5, note: some("windy")),
    Trip(id: 2, city: "Lima", km: 7.0, note: none(string)),
    Trip(id: 3, city: "Oslo", km: 3.2, note: none(string)),
  ])

  for trip in con.execute("SELECT * FROM trip ORDER BY id").rows(Trip):
    echo trip.id, " ", trip.city, " ", trip.km, " km, note: ",
      trip.note.get("-")

nbText: """
## Handle NULL and missing columns with Option

An `Option[T]` field accepts a NULL cell or a column the query does not return;
both decode to `none`.
"""

nbCodeInBlock:
  type User = object
    name: string
    age: Option[int64]
    nickname: Option[string]

  let con = newDatabase().connect()
  let users = con.execute("""
    SELECT 'Ada' AS name, NULL::BIGINT AS age
  """).toSeq(User)

  echo users[0].name, " age present: ", users[0].age.isSome
  echo "nickname present: ", users[0].nickname.isSome

nbText: """
## Missing required fields raise ValueError

A non-optional field must match a column, and its cells must not be NULL.
Both cases raise `ValueError` when the result is read.
"""

nbCodeInBlock:
  type User = object
    name: string
    age: int64

  let con = newDatabase().connect()
  try:
    discard con.execute("SELECT 'Ada' AS name").toSeq(User)
  except ValueError as e:
    echo e.msg
  try:
    discard con.execute("SELECT 'Ada' AS name, NULL::BIGINT AS age").toSeq(User)
  except ValueError as e:
    echo e.msg

nbText: """
## Decode nested STRUCT values

A nested object field maps to a DuckDB `STRUCT`; its fields match the struct
members by name, using the same rules as top-level fields.
"""

nbCodeInBlock:
  type Address = object
    city: string
    zip: int32
  type Customer = object
    name: string
    address: Address

  let con = newDatabase().connect()
  let customers = con.execute("""
    SELECT 'Ada' AS name, {'city': 'London', 'zip': 1000} AS address
  """).toSeq(Customer)

  echo customers[0].name, " lives in ", customers[0].address.city,
    " ", customers[0].address.zip

nbText: """
## Decode LIST columns into seq fields

A `seq[T]` field maps to a DuckDB `LIST` column; `seq[byte]` is the exception
and maps to `BLOB`. The element type must be a scalar type (including
`DecimalType`). For lists of
structs or maps, see [Lists, Structs and Maps](complex_types.html). Typed
`appendRows` accepts `seq` fields too when the table has a matching LIST
column; see [Loading Data Fast](../advanced/bulk_insert.html).
"""

nbCodeInBlock:
  type Order = object
    id: int64
    tags: seq[string]
    scores: seq[int32]

  let con = newDatabase().connect()
  let order = con.execute("""
    SELECT 1::BIGINT AS id, ['rush', 'gift'] AS tags,
      [10, 20]::INTEGER[] AS scores
  """).toSeq(Order)[0]

  echo order.id, " ", order.tags, " ", order.scores

nbText: """
## Decode MAP columns into Table fields

A `Table[K, V]` or `OrderedTable[K, V]` field reads a DuckDB `MAP` column
with scalar keys and values, including `DecimalType` values. `Table` is
unordered; use `OrderedTable` when the entry order matters. Write
`tables.Table`, because NimDrake has its own `Table` type for results.
"""

nbCodeInBlock:
  type Article = object
    labels: tables.Table[string, int32]

  let con = newDatabase().connect()
  let article = con.execute("""
    SELECT MAP {'featured': 1::INTEGER, 'archived': 0::INTEGER} AS labels
  """).toSeq(Article)[0]

  echo article.labels["featured"], " ", article.labels["archived"]

nbText: """
## Decode ENUM columns into Nim enums

A Nim enum field maps to a DuckDB `ENUM`. Labels must match `$value` for each
member. Create the named type with `createType` before using it in a table
(see [Tables from Nim Types](../basics/schema_creation.html)).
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

  for job in con.execute("SELECT * FROM job ORDER BY id").rows(Job):
    echo job.id, " ", job.state

nbText: """
## Read dates and timestamps into DateTime

A `DateTime` field reads `TIMESTAMP`, `DATE`, `TIMESTAMP_S`, `TIMESTAMP_MS`
and `TIMESTAMP_NS` columns. All values are read as UTC. `Timestamp`, `Time`,
`TimeInterval`, `Int128`, `Uuid` and `DecimalType` fields also map directly.
A `DecimalType` field accepts any `DECIMAL(w, s)` column.
"""

nbCodeInBlock:
  type Event = object
    name: string
    happensAt: DateTime
    delay: TimeInterval

  let con = newDatabase().connect()
  let event = con.execute("""
    SELECT 'launch' AS name,
      TIMESTAMP '2024-01-15 10:30:00' AS happensAt,
      INTERVAL '1 day 2 hours' AS delay
  """).toSeq(Event)[0]

  echo event.name, " at ", event.happensAt.format("yyyy-MM-dd HH:mm:ss")
  echo "delay: ", event.delay

nbText: """
## Decode one STRUCT column as the object

If none of the object's fields match a column and the result has exactly one
`STRUCT` column, NimDrake decodes that column as the object itself. This is
handy for tables that keep a payload struct in one column.
"""

nbCodeInBlock:
  type Profile = object
    name: string
    age: int32

  let con = newDatabase().connect()
  let profile = con.execute("""
    SELECT {'name': 'Ada', 'age': 36::INTEGER} AS profile
  """).toSeq(Profile)[0]

  echo profile.name, " is ", profile.age

nbText: """
## Reuse a destination sequence

`toSeqInto` replaces the contents of an existing `seq[T]`. Use it when you
decode repeatedly into the same sequence and want to avoid a new allocation
each time.
"""

nbCodeInBlock:
  type User = object
    name: string
    age: int64

  let con = newDatabase().connect()
  var users = @[User(name: "old", age: 0)]
  let result = con.execute("SELECT 'Ada' AS name, 36::BIGINT AS age")
  result.toSeqInto(users)
  echo users[0].name, " is ", users[0].age

nbSave
