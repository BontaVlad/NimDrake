import nimib, nimibook
import ../cookbook_theme
import nimdrake
import std/os

nbInit(theme = useCookbook)

nbText: """
# Running Queries

`execute` runs SQL and returns the result. This chapter covers the everyday
calls: printing a query, changing data, passing parameters, reading files,
streaming a large result, and catching errors.

## Run a query and print the result

`execute` returns a `QResult`. Print it with `echo` for a formatted table.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  let result = con.execute("""
    SELECT i, i * i AS square
    FROM range(1, 6) AS t(i)
    ORDER BY i
  """)
  echo result

nbText: """
## Run DDL and DML

`execute` is `discardable`, so you can call it as a plain statement for
`CREATE`, `INSERT`, `UPDATE`, and `DELETE`. The returned result is there if
you need it (for example, `rowsChanged`), and safe to ignore if you do not.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  con.execute("CREATE TABLE fruit (id INTEGER, name VARCHAR)")
  con.execute("INSERT INTO fruit VALUES (1, 'apple'), (2, 'banana')")
  con.execute("UPDATE fruit SET name = 'cherry' WHERE id = 2")
  con.execute("DELETE FROM fruit WHERE id = 1")
  echo con.execute("SELECT * FROM fruit ORDER BY id")

nbText: """
## Pass parameters

Pass values as a tuple after the SQL. DuckDB binds the tuple fields to the
`?` placeholders in order. This works for `SELECT` and for `INSERT` and
`UPDATE` too. Never paste user values into the SQL string.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  con.execute("CREATE TABLE user (id INTEGER, name VARCHAR, score DOUBLE)")
  con.execute("INSERT INTO user VALUES (?, ?, ?)", (1, "ada", 9.5))
  con.execute("INSERT INTO user VALUES (?, ?, ?)", (2, "linus", 7.0))
  con.execute("UPDATE user SET score = ? WHERE id = ?", (8.0, 2))

  echo con.execute("""
    SELECT id, name, score
    FROM user
    WHERE score >= ?
    ORDER BY id
  """, (8.0,))

nbText: """
## Pass named parameters

Write `$name` placeholders and pass a tuple or object whose field names match.
Values bind by name, so the field order in the tuple does not matter. A
missing or unused field raises `ValueError`. The same binding works with
`executeMaterialized` and `executeStreaming`.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  con.execute("CREATE TABLE user (id INTEGER, name VARCHAR, score DOUBLE)")
  con.execute("INSERT INTO user VALUES ($id, $name, $score)",
    (score: 9.5, name: "ada", id: 1))
  con.execute("INSERT INTO user VALUES ($id, $name, $score)",
    (id: 2, name: "linus", score: 7.0))

  echo con.execute(
    "SELECT id, name, score FROM user WHERE score >= $minScore ORDER BY id",
    (minScore: 8.0,))

nbText: """
## Run several statements in one call

`execute` accepts a script with several statements separated by semicolons.
DuckDB runs all of them and returns the result of the last statement.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  let result = con.execute("""
    CREATE TABLE item (id INTEGER, name VARCHAR);
    INSERT INTO item VALUES (1, 'a'), (2, 'b');
    SELECT * FROM item ORDER BY id
  """)
  echo result

nbText: """
## Query a CSV file directly

DuckDB can read files without importing them first. Pass the path as a
parameter so you never have to quote it yourself.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  let csvPath = getTempDir() / "cookbook_people.csv"
  writeFile(csvPath, "id,name\n1,alice\n2,bob\n")

  echo con.execute(
    "SELECT * FROM read_csv(?, header = true) ORDER BY id", (csvPath,))
  removeFile(csvPath)

nbText: """
The `readCsv(con, path)` helper wraps that query and binds the path for you.
Pass `header = false` when the file has no header row.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  let csvPath = getTempDir() / "cookbook_people_helper.csv"
  writeFile(csvPath, "id,name\n1,alice\n2,bob\n")
  echo con.readCsv(csvPath)
  removeFile(csvPath)

nbText: """
## Write and read Parquet

`COPY ... TO` writes a table to a file, and `read_parquet` reads it back.
Parquet keeps types and NULLs.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  con.execute("CREATE TABLE city (id INTEGER, name VARCHAR)")
  con.execute("INSERT INTO city VALUES (1, 'Oslo'), (2, 'Lima')")

  let parquetPath = getTempDir() / "cookbook_city.parquet"
  if fileExists(parquetPath):
    removeFile(parquetPath)

  con.execute("COPY city TO ? (FORMAT PARQUET)", (parquetPath,))
  echo con.execute(
    "SELECT * FROM read_parquet(?) ORDER BY id", (parquetPath,))
  removeFile(parquetPath)

nbText: """
`copyTo(con, query, path)` exports a query to Parquet by default (pass
`cfCsv` or `cfJson` for other formats), and `readParquet(con, path)` reads it
back. Both bind the path for you.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  con.execute("CREATE TABLE city (id INTEGER, name VARCHAR)")
  con.execute("INSERT INTO city VALUES (1, 'Oslo'), (2, 'Lima')")

  let parquetPath = getTempDir() / "cookbook_city_helper.parquet"
  if fileExists(parquetPath):
    removeFile(parquetPath)

  con.copyTo("SELECT * FROM city ORDER BY id", parquetPath)
  echo con.readParquet(parquetPath)
  removeFile(parquetPath)

nbText: """
`readJson(con, path)` reads a JSON file the same way:
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  let jsonPath = getTempDir() / "cookbook_city_helper.json"
  writeFile(jsonPath, "[{\"id\": 1, \"name\": \"Oslo\"}]\n")
  echo con.readJson(jsonPath)
  removeFile(jsonPath)

nbText: """
## Export a query to CSV

`COPY (query) TO ...` writes the result of any query to a file. Each option
in parentheses sets part of the format; `HEADER` adds the column names.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  con.execute("CREATE TABLE score (id INTEGER, points INTEGER)")
  con.execute("INSERT INTO score VALUES (1, 30), (2, 45), (3, 10)")

  let outPath = getTempDir() / "cookbook_scores.csv"
  if fileExists(outPath):
    removeFile(outPath)

  con.execute(
    "COPY (SELECT id, points FROM score WHERE points >= 30 ORDER BY id) " &
    "TO '" & outPath & "' (HEADER)")
  echo readFile(outPath)
  removeFile(outPath)

nbText: """
The `copyTo` helper does the same with the path bound as a parameter; pass
`cfCsv` to choose CSV (it includes a header row).
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  con.execute("CREATE TABLE score (id INTEGER, points INTEGER)")
  con.execute("INSERT INTO score VALUES (1, 30), (2, 45), (3, 10)")

  let outPath = getTempDir() / "cookbook_scores_helper.csv"
  if fileExists(outPath):
    removeFile(outPath)

  con.copyTo(
    "SELECT id, points FROM score WHERE points >= 30 ORDER BY id",
    outPath, cfCsv)
  echo readFile(outPath)
  removeFile(outPath)

nbText: """
## Stream a big result

`executeStreaming` reads the result one chunk at a time instead of loading it
all into memory. The stream keeps the connection busy until the loop ends, so
do not run another query on `con` inside the loop: DuckDB 2.x refuses it, and
1.x closes the stream. Open a second connection for that. If the query fails
while you read it, the loop raises `OperationError`.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  let stmt = con.newStatement("SELECT i FROM range(100_000) AS t(i)")

  var rows = 0
  for chunk in con.executeStreaming(stmt):
    rows += chunk.vector(0).bindAs(DuckType.BigInt).len
  echo "rows: ", rows

nbText: """
## Catch an error

Invalid SQL and database errors raise `OperationError`. Keep its message:
DuckDB includes the error kind and the SQL location.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  try:
    con.execute("THIS IS NOT VALID SQL")
  except OperationError as e:
    echo "query failed: ", e.msg

nbText: """
## More

* Build queries from Nim syntax with the [Query DSL](../advanced/query_dsl.html).
* Prepare a statement once and run it many times with
  [Prepared Statements](../advanced/prepared_statements.html).
* Group changes that must succeed together with [Transactions](transactions.html).
* Pause, watch progress, and cancel a query with
  [Long-Running Queries](../advanced/long_running_queries.html).
* Read columns and chunks directly in [Reading Results](working_with_results.html).
"""

nbSave
