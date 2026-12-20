import nimib, nimibook
import ./cookbook_theme
import nimdrake
import std/[options, strutils]

nbInit(theme = useCookbook)

nbText: """
# NimDrake Cookbook

Short, working recipes for using [DuckDB](https://duckdb.org) from Nim with
[NimDrake](https://github.com/BontaVlad/NimDrake).

Every recipe in this book runs when the book is built. The output under each
snippet is the real output of that code. If a recipe breaks, the build fails.

For the full list of procs and types, see the
[API reference](https://bontavlad.github.io/NimDrake/theindex.html).
"""

nbText: """
## A five-minute tour

This program shows the high-level API in one place. You describe your data
with a normal Nim object, and NimDrake creates the table, loads the rows, and
reads them back into the same object type.
"""

nbCode:
  type Trip = object
    id {.primaryKey.}: int64
    city: string
    km: float64
    note: Option[string]   # Option = nullable column

nbCodeInBlock:
  let con = newDatabase().connect()          # in-memory database

  con.createTable("trip", Trip, ifNotExists = true)   # CREATE TABLE from the object
  con.appendRows("trip", @[                  # fast bulk insert
    Trip(id: 1, city: "Oslo", km: 12.5, note: some("windy")),
    Trip(id: 2, city: "Lima", km: 7.0, note: none(string)),
    Trip(id: 3, city: "Oslo", km: 3.2, note: none(string)),
  ])

  # Query straight into objects; values are bound by name.
  for trip in con.all(Trip, "SELECT * FROM trip WHERE km > $min ORDER BY id", (min: 5.0)):
    echo trip.city, " ", trip.km, " km, note: ", trip.note.get("-")

  # One value? Ask for it as a Nim type.
  echo "total km: ", con.value(float64, "SELECT sum(km) FROM trip")

nbText: """
Next: change several rows as one unit, call Nim code from SQL, and query a
plain Nim `seq` with SQL. Any result can be printed with `echo`.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  con.execute("CREATE TABLE account (id INTEGER, balance INTEGER)")
  con.execute("INSERT INTO account VALUES (1, 100), (2, 0)")

  # All or nothing: commits at the end, rolls back if anything raises.
  con.transaction:
    con.execute("UPDATE account SET balance = balance - 30 WHERE id = 1")
    con.execute("UPDATE account SET balance = balance + 30 WHERE id = 2")

  # Any Nim proc or lambda can become a SQL function.
  con.registerScalar("label", proc(balance: int32): string =
    if balance >= 50: "ok" else: "low")

  # A seq of objects becomes a view you can join with real tables.
  type Owner = object
    id: int32
    name: string
  let owners = @[Owner(id: 1, name: "Ada"), Owner(id: 2, name: "Linus")]
  con.register(owners, name = "owner")

  echo con.execute("""
    SELECT o.name, a.balance, label(a.balance) AS status
    FROM account a JOIN owner o ON o.id = a.id
    ORDER BY a.id
  """)

nbText: """
## Which API should I use?

NimDrake has a high-level layer for everyday work and a low-level layer for
hot loops. Start at the top of this table and move down only when you need to.

| I want to… | Use |
| --- | --- |
| Run SQL and look at the result | `con.execute(sql)` and `echo` |
| Pass values into SQL safely | `con.execute(sql, (a, b))` or `$name` with `(name: v)` |
| Get rows as Nim objects | `con.all(T, sql)`, `con.one(T, sql)`, `con.stream(T, sql)` |
| Get one value | `con.value(int64, sql)` |
| Create a table from an object | `con.createTable("name", T)` with `{.primaryKey.}`, `{.sqlName: "x".}`, … |
| Insert many rows | `con.appendRows("name", rows)` |
| Group changes | `con.transaction:` |
| Read or write files | `con.readCsv`, `con.readParquet`, `con.copyTo` |
| Export a result | `result.toJson`, `result.toCsv`, `result.show(maxRows = 50)` |
| Call Nim from SQL | `registerScalar("name", proc …)`, `registerAggregate("name", State)`, `registerTableFunction` |
| Query a Nim `seq` with SQL | `con.register(items, name = "view")` |
| Build SQL from Nim syntax | the `query` DSL (`query(con, T):` for typed rows) |
| Read rows from an existing result | `result.rows(T)` or `result.toSeq(T)` (objects or tuples) |
| Process a huge result in pieces | `executeStreaming` |
| Read columns with no copies | `chunk["col"].bindAs DuckType.X` |

## How to read this book

* **Basics** covers opening a database, running SQL, reading results, and
  transactions. Read it in order if you are new.
* **Data Types** shows how DuckDB values map to Nim: objects, dates,
  decimals, lists, structs, maps, and Arrow.
* **Advanced Recipes** covers fast loading, prepared statements, the query
  DSL, your own SQL functions, threads, and long-running queries.

Most recipes open their own in-memory database, so each one runs on its own.
When a recipe only shows a fragment, `con` is a connection made like this:

```nim
import nimdrake

let con = newDatabase().connect()
```

The Arrow and Arraymancer chapters need optional features. Their examples run
only when the book is built with those features enabled.
"""
nbSave
