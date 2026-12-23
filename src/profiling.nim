## Per-query profiling trees from DuckDB's profiling info API.
##
## `withProfiling` enables profiling for the block without printing a profile
## and restores the connection's earlier profiling setting afterwards.
## `profile` copies the last query's profiling tree into owned Nim data.
import std/[strutils, tables]
import /[ffi, types, database, query, qresult, exceptions]

type
  ProfileNode* = object ## One node of a query's profiling tree.
    metrics*: Table[string, string] ## Metric name to value for this node.
    children*: seq[ProfileNode]     ## Child operator nodes.

proc takeString(value: duckdb_value): string =
  if value == nil:
    return ""
  let raw = duckdb_get_varchar(value)
  if raw != nil:
    result = $raw
    duckdb_free(raw)

proc readMetrics(info: duckdb_profiling_info): Table[string, string] =
  result = initTable[string, string]()
  var map = duckdb_profiling_info_get_metrics(info)
  if map == nil:
    return
  defer:
    duckdb_destroy_value(map.addr)
  if duckdb_is_null_value(map):
    return
  let count = duckdb_get_map_size(map).int
  for i in 0 ..< count:
    var key = duckdb_get_map_key(map, i.idx_t)
    var value = duckdb_get_map_value(map, i.idx_t)
    result[takeString(key)] = takeString(value)
    duckdb_destroy_value(key.addr)
    duckdb_destroy_value(value.addr)

proc readProfile(info: duckdb_profiling_info): ProfileNode =
  result.metrics = readMetrics(info)
  let childCount = duckdb_profiling_info_get_child_count(info).int
  result.children = newSeq[ProfileNode](childCount)
  for i in 0 ..< childCount:
    result.children[i] =
      readProfile(duckdb_profiling_info_get_child(info, i.idx_t))

runnableExamples:
  import nimdrake

  let con = newDatabase().connect()
  con.execute("PRAGMA enable_profiling='no_output';")
  con.execute("SELECT 42;")
  let p = con.profile
  doAssert p.metrics.len + p.children.len > 0
  con.execute("PRAGMA disable_profiling;")

proc profile*(con: Connection): ProfileNode =
  ## Returns the profiling tree of the connection's last query, copying every
  ## metric string and child node out of DuckDB's memory. Raises
  ## `OperationError` when no profiling information is available (profiling is
  ## disabled, or no query has run since it was enabled).
  let info = duckdb_get_profiling_info(con.rawHandle)
  if info == nil:
    raise newException(OperationError,
      "No profiling information available; enable profiling and run a query first")
  result = readProfile(info)

runnableExamples:
  import nimdrake

  let con = newDatabase().connect()
  con.execute("CREATE TABLE t (i INTEGER);")
  con.execute("INSERT INTO t VALUES (1), (2);")
  con.withProfiling:
    con.execute("SELECT i FROM t ORDER BY i;")
    let p = con.profile
    doAssert p.metrics.len + p.children.len > 0

template withProfiling*(con: Connection, body: untyped) =
  ## Runs `body` with query profiling enabled using `no_output` (so DuckDB
  ## prints no profile), then restores the connection's previous profiling
  ## setting. Read the tree with `profile` inside the block. If `body` raises,
  ## the setting is still restored.
  let previousSetting =
    block:
      var found = ""
      for chunk in con.execute(
          "SELECT coalesce(current_setting('enable_profiling'), '')"):
        found = chunk.bindAs(0, DuckType.Varchar)[0]
      found
  con.execute("PRAGMA enable_profiling='no_output';")
  try:
    body
  finally:
    if previousSetting.len == 0:
      con.execute("PRAGMA disable_profiling;")
    else:
      con.execute(
        "PRAGMA enable_profiling='" & previousSetting.replace("'", "''") & "';")
