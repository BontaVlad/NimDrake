## Scenario benchmarks: statements without a result, transactions and batches.
##
## Each NimDrake case `<x>_nim` has a floor `<x>_raw` with the same C calls:
##   - `execute(sql)`: `duckdb_query` (src/query.nim:687);
##   - `execute(sql, args)`: cached prepared statement + bind +
##     `duckdb_execute_prepared` (src/query.nim:696, 733);
##   - `transaction:`: `BEGIN TRANSACTION` / `COMMIT` through `execute`
##     (src/transaction.nim:20);
##   - `executeMany`: prepares once per call, BEGIN, bind + execute per row,
##     COMMIT (src/batch.nim:89-120);
##   - `executeScript`: `duckdb_extract_statements`, then prepare and execute
##     each statement, keeping every result (src/batch.nim:23-75).
## Every side writes to its own tables. Insert tables grow during the run
## (at most a few 100k rows), the same for both sides.
##
## Cases:
##   update_literal  UPDATE one row by key, SQL literal
##   insert_args     INSERT one row with `?` arguments
##   transaction     100 INSERTs with arguments in one transaction
##   execute_many    executeMany of 1000 rows
##   execute_script  a 4-statement script
import ../../src/nimdrake
import ./harness

const
  ScriptSql = """
    CREATE OR REPLACE TEMP TABLE sc AS SELECT range AS x FROM range(100);
    UPDATE sc SET x = x + 1;
    SELECT sum(x)::BIGINT FROM sc;
    DROP TABLE sc;"""

echo "DuckDB ", $duckdb_library_version()
let db = newDatabase()
let nimCon = db.connect()
let rawCon = db.connect()
for side in ["nim", "raw"]:
  nimCon.execute("CREATE TABLE kv_" & side &
    " (k BIGINT PRIMARY KEY, v BIGINT, s VARCHAR)")
  nimCon.execute("INSERT INTO kv_" & side &
    " SELECT range, 0, 'value ' || range FROM range(1000)")
  nimCon.execute("CREATE TABLE sink_" & side & " (k BIGINT, s VARCHAR)")
doAssert nimCon.statementCacheSize > 0

proc rawQuery(sql: string) =
  var res: duckdb_result
  doAssert duckdb_query(rawCon.rawHandle, sql.cstring, addr res) ==
    DuckDBSuccess, sql
  duckdb_destroy_result(addr res)

proc rawPrepare(sql: string): duckdb_prepared_statement =
  doAssert duckdb_prepare(rawCon.rawHandle, sql.cstring, addr result) ==
    DuckDBSuccess, sql

proc rawInsert(stmt: duckdb_prepared_statement, k: int64, s: string): int64 =
  doAssert duckdb_bind_int64(stmt, 1, k) == DuckDBSuccess
  doAssert duckdb_bind_varchar(stmt, 2, s.cstring) == DuckDBSuccess
  var res: duckdb_result
  doAssert duckdb_execute_prepared(stmt, addr res) == DuckDBSuccess
  result = int64(duckdb_rows_changed(addr res))
  duckdb_destroy_result(addr res)

var counter = 0'i64
proc nextKey(): int64 =
  inc counter
  counter

# --- update and insert -----------------------------------------------------

proc updateNim() = nimCon.execute("UPDATE kv_nim SET v = v + 1 WHERE k = 42")
proc updateRaw() = rawQuery("UPDATE kv_raw SET v = v + 1 WHERE k = 42")

let insertStmt = rawPrepare("INSERT INTO sink_raw VALUES (?, ?)")
proc insertNim() =
  nimCon.execute("INSERT INTO sink_nim VALUES (?, ?)", (nextKey(), "row"))
proc insertRaw() =
  doAssert rawInsert(insertStmt, nextKey(), "row") == 1

# --- transaction -----------------------------------------------------------

proc transactionNim() =
  nimCon.transaction:
    for i in 0 ..< 100:
      nimCon.execute("INSERT INTO sink_nim VALUES (?, ?)", (nextKey(), "tx"))
proc transactionRaw() =
  rawQuery("BEGIN TRANSACTION;")
  for i in 0 ..< 100:
    doAssert rawInsert(insertStmt, nextKey(), "tx") == 1
  rawQuery("COMMIT TRANSACTION;")

# --- batches ---------------------------------------------------------------

var manyRows: seq[(int64, string)]
for i in 0 ..< 1000:
  manyRows.add((int64(i), "many " & $i))

proc executeManyNim() =
  doAssert nimCon.executeMany("INSERT INTO sink_nim VALUES (?, ?)",
    manyRows) == 1000
proc executeManyRaw() =
  var stmt = rawPrepare("INSERT INTO sink_raw VALUES (?, ?)")
  rawQuery("BEGIN TRANSACTION;")
  var changed = 0'i64
  for row in manyRows:
    changed += rawInsert(stmt, row[0], row[1])
  rawQuery("COMMIT TRANSACTION;")
  duckdb_destroy_prepare(addr stmt)
  doAssert changed == 1000

proc scriptNim(): int64 =
  let results = nimCon.executeScript(ScriptSql)
  doAssert results.len == 4
  results[2].scalar(DuckType.BigInt)
proc scriptRaw(): int64 =
  var extracted: duckdb_extracted_statements
  let count = int(duckdb_extract_statements(rawCon.rawHandle, ScriptSql.cstring,
    addr extracted))
  doAssert count == 4
  var results: seq[duckdb_result]
  for i in 0 ..< count:
    var stmt: duckdb_prepared_statement
    doAssert duckdb_prepare_extracted_statement(rawCon.rawHandle, extracted,
      i.idx_t, addr stmt) == DuckDBSuccess
    var res: duckdb_result
    doAssert duckdb_execute_prepared(stmt, addr res) == DuckDBSuccess
    results.add res
    duckdb_destroy_prepare(addr stmt)
  duckdb_destroy_extracted(addr extracted)
  var chunk = duckdb_fetch_chunk(results[2])
  let data = duckdb_vector_get_data(duckdb_data_chunk_get_vector(chunk, 0))
  result = cast[ptr int64](data)[]
  duckdb_destroy_data_chunk(addr chunk)
  for r in results.mitems:
    duckdb_destroy_result(addr r)

# --- startup checks ----------------------------------------------------------

updateNim(); updateRaw()
doAssert nimCon.value(int64, "SELECT v FROM kv_nim WHERE k = 42") == 1
doAssert nimCon.value(int64, "SELECT v FROM kv_raw WHERE k = 42") == 1
insertNim(); insertRaw(); transactionNim(); transactionRaw()
executeManyNim(); executeManyRaw()
for side in ["nim", "raw"]:
  doAssert nimCon.value(int64, "SELECT count(*) FROM sink_" & side) == 1101
doAssert scriptNim() == 5050 and scriptRaw() == 5050

addCase("update_literal_nim", fast, updateNim)
addCase("update_literal_raw", fast, updateRaw)
addCase("insert_args_nim", fast, insertNim)
addCase("insert_args_raw", fast, insertRaw)
addCase("transaction_nim", slow, transactionNim)
addCase("transaction_raw", slow, transactionRaw)
addCase("execute_many_nim", slow, executeManyNim)
addCase("execute_many_raw", slow, executeManyRaw)
addCase("execute_script_nim", slow, proc() = (var v = scriptNim(); blackBox(v)))
addCase("execute_script_raw", slow, proc() = (var v = scriptRaw(); blackBox(v)))

runCases()
