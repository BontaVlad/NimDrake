import nimib, nimibook
import ../cookbook_theme
import nimdrake
import std/options

nbInit(theme = useCookbook)

nbText: """
# Prepared Statements

Prepare a SQL statement once and run it many times with different values. For
a single query with arguments, `con.execute(sql, (a, b))` already prepares the
statement for you — see
[Running Queries](../basics/query_execution.html). Use `newStatement` when you
want to reuse a prepared statement in a loop, bind named parameters, or stream
its result.
"""

nbText: """
## Prepare once and run in a loop

`newStatement` prepares the SQL once. Pass each row of values as a tuple to
`executeMaterialized`.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  con.execute("CREATE TABLE item (id BIGINT, name VARCHAR)")

  let stmt = con.newStatement("INSERT INTO item VALUES (?, ?)")
  for i in 1 .. 3:
    con.executeMaterialized(stmt, (int64(i), "item" & $i))

  echo con.execute("SELECT * FROM item ORDER BY id")

nbText: """
A `Statement` owns a native handle, is move-only, and must not outlive its
connection. Reuse the prepared statement instead of calling `newStatement`
inside the loop.
"""

nbText: """
## Read a prepared SELECT as objects

Prepared `SELECT` statements stream with `executeStreaming(stmt, args)`.
Decode the streaming result lazily with `rows(T)`, or use
`executeMaterialized` for a small result and call `toSeq(T)`.
"""

nbCodeInBlock:
  type Person = object
    id: int64
    name: string

  let con = newDatabase().connect()
  con.execute("CREATE TABLE person (id BIGINT, name VARCHAR)")
  con.execute("INSERT INTO person VALUES (1, 'Ada'), (2, 'Linus'), (3, 'Grace')")

  let stmt = con.newStatement(
    "SELECT id, name FROM person WHERE id >= ? ORDER BY id")
  for person in con.executeStreaming(stmt, (2'i64,)).rows(Person):
    echo person.id, " ", person.name

nbText: """
A streaming result keeps the connection busy until you read it to the end.
Use `executeMaterialized` when the result is small or you need it in memory.
"""

nbText: """
## Bind NULL with Option

The tuple overloads accept `Option[T]` fields: `some(value)` binds a value and
`none(T)` binds SQL NULL. When you bind by hand with `bindVal`, pass an
`Option[T]` the same way; `bindNull(stmt, index)` is the lower-level call that
binds NULL directly.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  con.execute("CREATE TABLE note (id BIGINT, text VARCHAR)")

  let stmt = con.newStatement("INSERT INTO note VALUES (?, ?)")
  con.executeMaterialized(stmt, (1'i64, some("hello")))
  con.executeMaterialized(stmt, (2'i64, none(string)))

  echo con.execute("SELECT * FROM note ORDER BY id")

nbText: """
## Use named parameters

Write `$name` placeholders when names read better than `?`. Resolve each name
once with `bindParameter`, bind a value, then execute the statement without
arguments.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  let stmt = con.newStatement(
    "SELECT CAST($value AS BIGINT) AS value, $label AS label")

  discard stmt.bindVal(stmt.bindParameter("value"), 42'i64)
  discard stmt.bindVal(stmt.bindParameter("label"), "answer")
  echo con.executeMaterialized(stmt)

nbText: """
`bindParameter` returns the 1-based index of the named placeholder and raises
if the name is unknown. Call `executeStreaming(stmt)` instead of
`executeMaterialized(stmt)` when the statement returns rows you want to stream.

You can also bind named parameters directly from a tuple or object whose field
names match the placeholders. Matching is exact first, then case-insensitive;
a missing parameter field or an unused tuple field raises `ValueError`.
Positional `?` placeholders still bind by position, even when you pass a named
tuple.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  con.execute("CREATE TABLE note (id BIGINT, text VARCHAR)")

  let ins = con.newStatement("INSERT INTO note VALUES ($id, $text)")
  con.executeMaterialized(ins, (text: "first", id: 1'i64))
  con.executeMaterialized(ins, (id: 2'i64, text: "second"))

  let sel = con.newStatement(
    "SELECT id, text FROM note WHERE id >= $minId ORDER BY id")
  for chunk in con.executeStreaming(sel, (minId: 2'i64,)):
    for text in chunk.vector(1).bindAs(DuckType.Varchar):
      echo text

  echo con.execute("SELECT * FROM note ORDER BY id")

nbText: """
## Inspect parameter types

`stmt.parameters` iterates over the placeholders and reports the parameter
type DuckDB inferred. Positional `?` parameters are named `"1"`, `"2"`, and so
on.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  con.execute("CREATE TABLE people (id BIGINT, name VARCHAR, active BOOLEAN)")
  let stmt = con.newStatement("INSERT INTO people VALUES (?, ?, ?)")

  for param in stmt.parameters:
    echo param.idx, " '", param.name, "' -> ", param.tpy

nbText: """
A parameter with no type context, such as `$label` in a bare `SELECT`, reports
`DuckType.Invalid` until DuckDB infers it during execution; add a cast like
`CAST($label AS VARCHAR)` when you need a known type.
"""

nbText: """
## Choose executeMaterialized or executeStreaming

| Statement | Use |
| --- | --- |
| `INSERT`, `UPDATE`, `DELETE` | `executeMaterialized` — DML never streams |
| Small `SELECT` you want in memory | `executeMaterialized` (or `con.execute`) |
| Large `SELECT` processed chunk by chunk | `executeStreaming` |

`executeStreaming` raises `OperationError` if the statement does not produce a
streaming result. Iterating a streaming result keeps the connection busy until
it is done.
"""

nbSave
