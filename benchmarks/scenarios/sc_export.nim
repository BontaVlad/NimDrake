## Scenario benchmarks: displaying and exporting results. TPC-H SF0.1 in
## memory.
##
## Every case runs its query and formats the whole result, as a user does
## with `echo con.execute(sql)` or `con.execute(sql).toCsv()`. There is no raw
## C equivalent of NimDrake's Nim-side formatting; the comparison is DuckDB's
## own writer producing the same format to a file (`COPY ... TO`), which also
## runs the query:
##   tocsv_*   q.toCsv()  vs  copy_csv_*   COPY TO (FORMAT CSV, HEADER)
##   tojson_*  $q.toJson() vs  copy_json_*  COPY TO (FORMAT JSON, ARRAY true)
##   show_* / dollar_*: q.show() (20 rows) and $q, no comparison
## Sizes: page = 100 customers, customer = all 15k.
import std/[os, json, strutils, sugar]
import ../../src/nimdrake
import ../tpch_data
import ./[harness, rawc]

const
  PageSql = "SELECT * FROM customer WHERE c_custkey <= 100 ORDER BY c_custkey"
  CustomerSql = "SELECT * FROM customer ORDER BY c_custkey"

let dir = currentSourcePath.parentDir.parentDir.parentDir / "nimcache" /
  "scenario-files"
createDir(dir)
echo "DuckDB ", $duckdb_library_version()
let db = newDatabase()
let nimCon = db.connect()
let rawCon = db.connect()
nimCon.loadTpch("0.1")

proc copyNative(sql, path, options: string) =
  rawExec(rawCon, "COPY (" & sql & ") TO '" & path & "' " & options)

for (label, sql, rows) in [("page", PageSql, 100), ("customer", CustomerSql, 15_000)]:
  capture label, sql, rows:
    let csvPath = dir / ("export_" & label & ".csv")
    let jsonPath = dir / ("export_" & label & ".json")
    proc toCsvNim(): string = nimCon.execute(sql).toCsv()
    proc toJsonNim(): string = $nimCon.execute(sql).toJson()
    when declared(toJsonString):
      proc toJsonStrNim(): string = nimCon.execute(sql).toJsonString()
    proc showNim(): string = nimCon.execute(sql).show()
    proc dollarNim(): string = $nimCon.execute(sql)
    proc copyCsv() = copyNative(sql, csvPath, "(FORMAT CSV, HEADER)")
    proc copyJson() = copyNative(sql, jsonPath, "(FORMAT JSON, ARRAY true)")

    # Startup checks: same row counts as DuckDB's writers.
    copyCsv(); copyJson()
    doAssert toCsvNim().strip.splitLines.len == rows + 1
    doAssert readFile(csvPath).strip.splitLines.len == rows + 1
    doAssert parseJson(toJsonNim()).len == rows
    when declared(toJsonString):
      doAssert toJsonStrNim() == toJsonNim()
    doAssert parseJson(readFile(jsonPath)).len == rows
    doAssert showNim().len > 0 and dollarNim().len > 0

    let speed = if rows <= 100: fast else: slow
    addCase("tocsv_" & label & "_nim", speed, proc() = (var v = toCsvNim(); blackBox(v)))
    addCase("copy_csv_" & label, speed, copyCsv)
    addCase("tojson_" & label & "_nim", speed, proc() = (var v = toJsonNim(); blackBox(v)))
    when declared(toJsonString):
      addCase("tojsonstr_" & label & "_nim", speed, proc() = (var v = toJsonStrNim(); blackBox(v)))
    addCase("copy_json_" & label, speed, copyJson)
    addCase("show_" & label & "_nim", speed, proc() = (var v = showNim(); blackBox(v)))
    addCase("dollar_" & label & "_nim", speed, proc() = (var v = dollarNim(); blackBox(v)))

runCases()
