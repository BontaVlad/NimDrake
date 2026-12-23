## Multi-statement scripts and batch execution over many argument rows.
##
## - `statements` parses a SQL script and yields one prepared `Statement` per
##   statement, preparing each lazily just before it is yielded so later
##   statements can depend on tables or data created by earlier ones.
## - `executeScript` runs every statement in a script and returns each
##   materialized result.
## - `executeMany` prepares one statement once and runs it for every row of a
##   tuple or object collection inside a single transaction.
import /[ffi, types, database, query, qresult, exceptions]

runnableExamples:
  import nimdrake

  let con = newDatabase().connect()
  con.execute("CREATE TABLE t (i INTEGER);")
  var n = 0
  for stmt in con.statements("INSERT INTO t VALUES (1); INSERT INTO t VALUES (2);"):
    discard con.executeMaterialized(stmt)
    inc n
  doAssert n == 2

iterator statements*(con: Connection, sql: string): Statement =
  ## Extracts the statements of `sql` and yields them as prepared
  ## `Statement`s, one at a time. Each statement is prepared only right before
  ## it is yielded, so later statements may reference objects created by
  ## earlier ones. The extracted-statement handle is always destroyed, even on
  ## error or early `break`.
  ##
  ## Raises `OperationError` naming the statement number if extraction or
  ## preparation fails.
  var extracted: duckdb_extracted_statements
  let count = duckdb_extract_statements(con.rawHandle, sql.cstring, extracted.addr)
  try:
    let extractError = duckdb_extract_statements_error(extracted)
    if extractError != nil and extractError[0] != '\0':
      raise newException(OperationError, "statement 1 failed: " & $extractError)
    for i in 0 ..< count.int:
      var statement: Statement
      if duckdb_prepare_extracted_statement(
          con.rawHandle, extracted, i.idx_t, statement.addr):
        let msg =
          if statement.rawHandle != nil: $duckdb_prepare_error(statement)
          else: "failed to prepare statement"
        raise newException(
          OperationError, "statement " & $(i + 1) & " failed: " & msg)
      yield statement
  finally:
    duckdb_destroy_extracted(extracted.addr)

runnableExamples:
  import nimdrake

  let con = newDatabase().connect()
  let results = con.executeScript("""
    CREATE TABLE t (i INTEGER);
    INSERT INTO t VALUES (1), (2);
    SELECT i FROM t ORDER BY i;
  """)
  doAssert results.len == 3
  doAssert results[2].scalar(DuckType.Integer) == 1'i32

proc executeScript*(con: Connection, sql: string): seq[QResult[Materialized]] =
  ## Executes every statement in `sql` and returns one materialized result per
  ## statement, in order. Statements run one after another, so a later one can
  ## use objects created by an earlier one.
  ##
  ## Raises `OperationError` naming the statement number if any statement
  ## fails; statements already executed before the failure keep their effects.
  result = @[]
  var number = 0
  for statement in con.statements(sql):
    inc number
    try:
      result.add con.executeMaterialized(statement)
    except OperationError as error:
      raise newException(
        OperationError, "statement " & $number & " failed: " & error.msg)

runnableExamples:
  import nimdrake

  let con = newDatabase().connect()
  con.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, name VARCHAR);")
  let changed = con.executeMany(
    "INSERT INTO t VALUES (?, ?);", [(1, "a"), (2, "b")])
  doAssert changed == 2

proc executeMany*[T: tuple or object](
    con: Connection, query: Query, rows: openArray[T]): int {.discardable.} =
  ## Prepares `query` once and runs it for every row in `rows`. Positional
  ## placeholders (`?`, `$1`) bind fields in order; named placeholders
  ## (`$name`) bind by field name (exact first, then case-insensitive).
  ##
  ## All rows run in one transaction: if any row fails, every change made by
  ## this call is rolled back and the error is re-raised. When the caller
  ## already has a transaction open, the rows run inside it and no commit or
  ## rollback is issued for that outer transaction.
  ##
  ## Returns the total number of rows changed by `query` across all rows.
  let statement = con.newStatement(query)
  if rows.len == 0:
    return 0
  result = 0
  let ownTransaction = not con.transactionActive()
  if ownTransaction:
    con.execute("BEGIN TRANSACTION;")
  try:
    for row in rows:
      result += con.executeMaterialized(statement, row).rowsChanged
    if ownTransaction:
      con.execute("COMMIT TRANSACTION;")
  except Exception:
    if ownTransaction:
      try:
        con.execute("ROLLBACK TRANSACTION;")
      except Exception:
        discard # report the original error
    raise
