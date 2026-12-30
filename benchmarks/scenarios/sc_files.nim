## Scenario benchmarks: reading and writing files.
## Data: the 15k TPC-H customers, written once at startup to
## nimcache/scenario-files/ as CSV, Parquet and JSON.
##
## NimDrake binds the path as a parameter through the statement cache
## (src/files.nim:22-58: `con.execute(sql, (path, ...))`). The floor uses the
## same SQL text, prepared once, bind, `duckdb_execute_prepared`. The read
## cases time the query producing a materialized result (rows are not decoded
## into Nim; that is sc_fetch). Write cases overwrite their own file.
##
## Cases:
##   read_csv / read_parquet / read_json   readCsv / readParquet / readJson
##   copy_csv / copy_parquet / copy_json   copyTo(customer, path, format)
import std/os
import ../../src/nimdrake
import ../tpch_data
import ./[harness, rawc]

let dir = currentSourcePath.parentDir.parentDir.parentDir / "nimcache" /
  "scenario-files"
createDir(dir)
let csvPath = dir / "customer.csv"
let parquetPath = dir / "customer.parquet"
let jsonPath = dir / "customer.json"

echo "DuckDB ", $duckdb_library_version(), ", files in ", dir
let db = newDatabase()
let nimCon = db.connect()
let rawCon = db.connect()
nimCon.loadTpch("0.1")
rawExec(rawCon, "COPY customer TO '" & csvPath & "' (FORMAT CSV, HEADER)")
rawExec(rawCon, "COPY customer TO '" & parquetPath & "' (FORMAT PARQUET)")
rawExec(rawCon, "COPY customer TO '" & jsonPath & "' (FORMAT JSON)")

# Floors: the SQL text NimDrake builds, prepared once.
let csvStmt = rawPrepare(rawCon, "SELECT * FROM read_csv(?, header = ?)")
let parquetStmt = rawPrepare(rawCon, "SELECT * FROM read_parquet(?)")
let jsonStmt = rawPrepare(rawCon, "SELECT * FROM read_json(?)")

proc runStmt(stmt: duckdb_prepared_statement): int64 =
  var res: duckdb_result
  checkExecuted(duckdb_execute_prepared(stmt, addr res), res)
  result = int64(duckdb_row_count(addr res))
  duckdb_destroy_result(addr res)

proc bindPath(stmt: duckdb_prepared_statement, path: string) =
  doAssert duckdb_bind_varchar(stmt, 1, path.cstring) == DuckDBSuccess

proc readCsvNim(): int = nimCon.readCsv(csvPath).len
proc readCsvRaw(): int64 =
  bindPath(csvStmt, csvPath)
  doAssert duckdb_bind_boolean(csvStmt, 2, true) == DuckDBSuccess
  runStmt(csvStmt)
proc readParquetNim(): int = nimCon.readParquet(parquetPath).len
proc readParquetRaw(): int64 =
  bindPath(parquetStmt, parquetPath)
  runStmt(parquetStmt)
proc readJsonNim(): int = nimCon.readJson(jsonPath).len
proc readJsonRaw(): int64 =
  bindPath(jsonStmt, jsonPath)
  runStmt(jsonStmt)

const CopySql = "SELECT * FROM customer"
let outCsv = [dir / "out_nim.csv", dir / "out_raw.csv"]
let outParquet = [dir / "out_nim.parquet", dir / "out_raw.parquet"]
let outJson = [dir / "out_nim.json", dir / "out_raw.json"]
let copyCsvStmt = rawPrepare(rawCon, "COPY (" & CopySql & ") TO ? (FORMAT CSV, HEADER)")
let copyParquetStmt = rawPrepare(rawCon, "COPY (" & CopySql & ") TO ? (FORMAT PARQUET)")
let copyJsonStmt = rawPrepare(rawCon, "COPY (" & CopySql & ") TO ? (FORMAT JSON)")

proc copyRaw(stmt: duckdb_prepared_statement, path: string) =
  bindPath(stmt, path)
  discard runStmt(stmt) # COPY returns one row holding the count

# --- startup checks ----------------------------------------------------------

doAssert readCsvNim() == 15_000 and readCsvRaw() == 15_000
doAssert readParquetNim() == 15_000 and readParquetRaw() == 15_000
doAssert readJsonNim() == 15_000 and readJsonRaw() == 15_000
nimCon.copyTo(CopySql, outCsv[0], cfCsv); copyRaw(copyCsvStmt, outCsv[1])
nimCon.copyTo(CopySql, outParquet[0], cfParquet); copyRaw(copyParquetStmt, outParquet[1])
nimCon.copyTo(CopySql, outJson[0], cfJson); copyRaw(copyJsonStmt, outJson[1])
for pair in [outCsv, outParquet, outJson]:
  doAssert getFileSize(pair[0]) == getFileSize(pair[1]), pair[0]

addCase("read_csv_nim", slow, proc() = (var v = readCsvNim(); blackBox(v)))
addCase("read_csv_raw", slow, proc() = (var v = readCsvRaw(); blackBox(v)))
addCase("read_parquet_nim", slow, proc() = (var v = readParquetNim(); blackBox(v)))
addCase("read_parquet_raw", slow, proc() = (var v = readParquetRaw(); blackBox(v)))
addCase("read_json_nim", slow, proc() = (var v = readJsonNim(); blackBox(v)))
addCase("read_json_raw", slow, proc() = (var v = readJsonRaw(); blackBox(v)))
addCase("copy_csv_nim", slow, proc() = nimCon.copyTo(CopySql, outCsv[0], cfCsv))
addCase("copy_csv_raw", slow, proc() = copyRaw(copyCsvStmt, outCsv[1]))
addCase("copy_parquet_nim", slow, proc() = nimCon.copyTo(CopySql, outParquet[0], cfParquet))
addCase("copy_parquet_raw", slow, proc() = copyRaw(copyParquetStmt, outParquet[1]))
addCase("copy_json_nim", slow, proc() = nimCon.copyTo(CopySql, outJson[0], cfJson))
addCase("copy_json_raw", slow, proc() = copyRaw(copyJsonStmt, outJson[1]))

runCases()
