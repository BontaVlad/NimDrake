## Helpers for reading and writing files with DuckDB: `readCsv`, `readParquet`,
## `readJson`, and `copyTo`.
##
## Each reader runs a `SELECT * FROM read_*` query and binds the file path as
## a prepared-statement parameter, so a path never needs to be quoted or
## escaped in SQL. `copyTo` exports the result of a query to CSV, Parquet, or
## JSON.
##
## .. warning:: In `copyTo`, the `query` string is SQL text spliced into
##   `COPY (…) TO`; it is trusted SQL, not a parameter. Never build `query`
##   from untrusted input.

import std/strutils
import /[database, query, qresult]

type
  CopyFormat* = enum ## File format used by `copyTo`.
    cfCsv     ## CSV with a header row (`FORMAT CSV, HEADER`).
    cfParquet ## Apache Parquet (`FORMAT PARQUET`).
    cfJson    ## Newline-delimited JSON, one object per line (`FORMAT JSON`).

proc readCsv*(con: Connection, path: string,
    header = true): QResult[Materialized] =
  ## Reads a CSV file as a query result. `header = true` (the default) treats
  ## the first row as column names. The path and header flag are bound as
  ## prepared-statement parameters.
  con.execute("SELECT * FROM read_csv(?, header = ?)", (path, header))

proc readParquet*(con: Connection, path: string): QResult[Materialized] =
  ## Reads a Parquet file as a query result, preserving column types and
  ## NULLs. The path is bound as a prepared-statement parameter.
  con.execute("SELECT * FROM read_parquet(?)", (path,))

proc readJson*(con: Connection, path: string): QResult[Materialized] =
  ## Reads a JSON file as a query result. The path is bound as a
  ## prepared-statement parameter.
  con.execute("SELECT * FROM read_json(?)", (path,))

proc copyTo*(con: Connection, query: string, path: string,
    format: CopyFormat = cfParquet) =
  ## Writes the result of `query` to `path` in `format` (`cfParquet` by
  ## default). `query` is trusted SQL text spliced into `COPY (query) TO …`
  ## (a trailing semicolon is dropped); never build it from untrusted input.
  ## The output path is bound as a prepared-statement parameter.
  var sqlQuery = query.strip()
  while sqlQuery.endsWith(";"):
    sqlQuery.setLen(sqlQuery.len - 1)
    sqlQuery = sqlQuery.strip()
  let options = case format
    of cfCsv: "(FORMAT CSV, HEADER)"
    of cfParquet: "(FORMAT PARQUET)"
    of cfJson: "(FORMAT JSON)"
  con.execute("COPY (" & sqlQuery & ") TO ? " & options, (path,))
