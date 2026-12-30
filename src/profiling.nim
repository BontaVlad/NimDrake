## Per-query profiling trees from DuckDB's profiling info API.
##
## `withProfiling` enables profiling for the block without printing a profile
## and restores the connection's earlier profiling settings afterwards; an
## overload also chooses which metrics DuckDB collects. `profile` copies the
## last query's profiling tree into owned Nim data, and `profileQuery` runs one
## query and returns its tree.
##
## Reading a tree: `operators` walks the operator nodes with their depth,
## `find` selects operators by name, `name`, `timing`, `rows` and
## `extraInfo` read one operator, and `latency`, `cpuTime` and
## `queryMetrics` read the whole query. `$` renders the tree one operator per
## line, like DuckDB's `EXPLAIN ANALYZE`. `explain` returns the physical plan
## of a query without running it.
##
## `cpuTime` (operator time summed over all threads) divided by `latency`
## (the query's wall time) shows how many threads the query kept busy.
##
## The readers follow DuckDB 2.x's layout: an empty root whose children are
## the operator tree and unnamed groups of query-wide metrics (query, io,
## system, optimizer, planner, ...). On DuckDB 1.x they find no operators and
## return zeros; read `metrics` directly there.
import std/[strutils, tables]
import /[ffi, types, database, query, qresult, exceptions]

type
  ProfileNode* = object ## One node of a query's profiling tree.
    metrics*: Table[string, string] ## Metric name to value for this node.
    children*: seq[ProfileNode]     ## Child nodes.

  ProfileNodeKind* = enum ## What a `ProfileNode` describes.
    pnkQuery    ## The root: the whole query.
    pnkOperator ## One physical operator (scan, join, aggregate, ...).
    pnkMetrics  ## A group of query-wide metrics.

template parseFloatOr(raw: string, default: float): float =
  (try: parseFloat(raw) except ValueError: default)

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

# ---------------------------------------------------------------------------
# Reading one node
# ---------------------------------------------------------------------------

proc metric*(node: ProfileNode, name: string, default = ""): string =
  ## The value of metric `name` on this node, or `default` when DuckDB did not
  ## report it.
  node.metrics.getOrDefault(name, default)

proc metricFloat*(node: ProfileNode, name: string, default = 0.0): float =
  ## Metric `name` as a number, or `default` when it is missing or not a
  ## number.
  let raw = node.metrics.getOrDefault(name)
  if raw.len == 0:
    return default
  try:
    parseFloat(raw)
  except ValueError:
    default

proc metricInt*(node: ProfileNode, name: string, default = 0): int =
  ## Metric `name` as an integer, or `default` when it is missing or not a
  ## number.
  let raw = node.metrics.getOrDefault(name)
  if raw.len == 0:
    return default
  try:
    parseInt(raw)
  except ValueError:
    try:
      int(parseFloat(raw))
    except ValueError:
      default

proc firstMetric(node: ProfileNode, names: openArray[string]): string =
  for n in names:
    let value = node.metrics.getOrDefault(n)
    if value.len > 0:
      return value

proc kind*(node: ProfileNode): ProfileNodeKind =
  ## Whether `node` is the query root, an operator or a group of query-wide
  ## metrics.
  if node.firstMetric(["name", "type"]).len > 0: pnkOperator
  elif node.metrics.len == 0: pnkQuery
  else: pnkMetrics

proc metricsGroup(node: ProfileNode): string =
  ## Name of a metrics group, inferred from the metrics it holds.
  let m = node.metrics
  if "sql" in m or "cpu_time" in m: "query"
  elif "total_bytes_read" in m: "io"
  elif "peak_buffer_memory" in m or "blocked_thread_time" in m: "system"
  elif "binding_time" in m: "planner"
  elif "create_plan" in m: "physical_planner"
  elif "join_order" in m or "filter_pushdown" in m: "optimizer"
  elif m.len == 1 and "total_time" in m: "parser"
  else: "metrics"

proc name*(node: ProfileNode): string =
  ## The operator's name (for example `TABLE_SCAN`, `HASH_JOIN`); `QUERY` for
  ## the root; the group's name (`query`, `io`, `system`, `optimizer`, ...)
  ## for a metrics group.
  case node.kind
  of pnkOperator: node.firstMetric(["name", "type"])
  of pnkQuery: "QUERY"
  of pnkMetrics: node.metricsGroup

proc operatorType*(node: ProfileNode): string =
  ## The operator's type, which groups operators by kind: every scan is a
  ## `TABLE_SCAN` (its `name` says what it reads, for example
  ## `READ_PARQUET`); "" for nodes that are not operators.
  if node.kind == pnkOperator:
    node.firstMetric(["type", "name"])
  else:
    ""

proc timing*(node: ProfileNode): float =
  ## Seconds an operator spent, summed over all threads.
  node.metric("timing").parseFloatOr(0.0)

proc rows*(node: ProfileNode): int =
  ## Rows an operator produced.
  let raw = node.metric("intermediate_rows")
  try: parseInt(raw) except ValueError: 0

proc oneLine(text: string): string =
  ## Joins a multi-line metric value into one line.
  for line in text.splitLines:
    let part = line.strip
    if part.len > 0:
      if result.len > 0:
        result.add "; "
      result.add part

proc extraInfo*(node: ProfileNode): string =
  ## An operator's details on one line: projections, pushed-down filters,
  ## files and row groups read, join conditions, estimated cardinality.
  result = node.metric("extra_info").oneLine
  if result.len >= 2 and result[0] == '{' and result[^1] == '}':
    result = result[1 .. ^2].strip

# ---------------------------------------------------------------------------
# Reading the whole query
# ---------------------------------------------------------------------------

iterator nodes*(node: ProfileNode): tuple[depth: int, node: ProfileNode] =
  ## Every node of the tree, depth-first in DuckDB's child order, with its
  ## depth (the root is 0). Includes the metrics groups; use `operators` for
  ## operators only.
  var stack = @[(0, unsafeAddr node)]
  while stack.len > 0:
    let (depth, current) = stack.pop()
    yield (depth, current[])
    for i in countdown(current[].children.high, 0):
      stack.add((depth + 1, unsafeAddr current[].children[i]))

iterator operators*(root: ProfileNode): tuple[depth: int, node: ProfileNode] =
  ## The operator nodes of the tree, depth-first, with their depth counted
  ## from the topmost operator (0).
  var stack: seq[(int, ptr ProfileNode)]
  for i in countdown(root.children.high, 0):
    stack.add((0, unsafeAddr root.children[i]))
  while stack.len > 0:
    let (depth, current) = stack.pop()
    if current[].kind == pnkOperator:
      yield (depth, current[])
      for i in countdown(current[].children.high, 0):
        stack.add((depth + 1, unsafeAddr current[].children[i]))

proc find*(root: ProfileNode, operator: string): seq[ProfileNode] =
  ## Every operator whose name or type is `operator`, in depth-first order:
  ## `"TABLE_SCAN"` finds every scan, `"READ_PARQUET"` only Parquet scans,
  ## `"HASH_JOIN"` the hash joins.
  for _, n in root.operators:
    if n.name == operator or n.operatorType == operator:
      result.add n

proc queryMetrics*(root: ProfileNode): Table[string, string] =
  ## Every query-wide metric, prefixed with its group's name:
  ## `query.total_time`, `query.cpu_time`, `io.total_bytes_read`,
  ## `system.peak_buffer_memory`, ...
  for child in root.children:
    if child.kind == pnkMetrics:
      let group = child.metricsGroup
      for k, v in child.metrics:
        result[group & "." & k] = v

proc latency*(root: ProfileNode): float =
  ## Wall-clock seconds of the query (`query.total_time`); 0 when not
  ## collected.
  root.queryMetrics.getOrDefault("query.total_time").parseFloatOr(0.0)

proc cpuTime*(root: ProfileNode): float =
  ## Seconds of operator time summed over all threads (`query.cpu_time`); 0
  ## when not collected.
  root.queryMetrics.getOrDefault("query.cpu_time").parseFloatOr(0.0)

proc `$`*(root: ProfileNode): string =
  ## Renders the query one operator per line, indented by depth:
  ## `TABLE_SCAN rows=114160 time=0.4500s Filters: ...`. The first line shows
  ## the query's wall time and CPU time when collected.
  result = "QUERY latency=" & formatFloat(root.latency, ffDecimal, 4) & "s"
  let cpu = root.cpuTime
  if cpu > 0:
    result.add " cpu=" & formatFloat(cpu, ffDecimal, 4) & "s"
  for depth, n in root.operators:
    result.add '\n'
    result.add repeat("  ", depth + 1)
    result.add n.name & " rows=" & $n.rows & " time=" &
      formatFloat(n.timing, ffDecimal, 4) & "s"
    let extra = n.extraInfo
    if extra.len > 0:
      result.add ' '
      result.add extra

# ---------------------------------------------------------------------------
# Enabling profiling
# ---------------------------------------------------------------------------

type
  ProfilingState = object
    enabled: string       ## `enable_profiling` before the block; "" when off.
    changedMetrics: bool  ## Whether `tracked_metrics` was changed.
    metrics: seq[string]  ## `tracked_metrics` before the block.

proc currentSetting(con: Connection, name: string): string =
  ## The setting's current value as text, "" when unset — what
  ## `SELECT coalesce(current_setting(name)::VARCHAR, '')` returns, read
  ## through the C API instead of a SQL statement: 0.5 us instead of ~227 us,
  ## which was ~40% of `withProfiling`'s overhead. Checked
  ## equal to the SQL query in 8 profiling states on DuckDB 1.5.6, 2.0.1 and
  ## main. `duckdb_client_context_get_config_option` is stable since 1.5.6.
  var ctx: duckdb_client_context
  duckdb_connection_get_client_context(con.rawHandle, addr ctx)
  var scope: duckdb_config_option_scope
  var value = duckdb_client_context_get_config_option(ctx, name.cstring, addr scope)
  if not value.isNil:
    if not duckdb_is_null_value(value):
      let text = duckdb_get_varchar(value)
      result = $text
      duckdb_free(text)
    duckdb_destroy_value(addr value)
  duckdb_destroy_client_context(addr ctx)

proc quoted(value: string): string =
  "'" & value.replace("'", "''") & "'"

proc listLiteral(items: openArray[string]): string =
  result = "["
  for i, item in items:
    if i > 0:
      result.add ", "
    result.add quoted(item)
  result.add "]"

proc beginProfiling(con: Connection, metrics: openArray[string]): ProfilingState =
  ## Saves the profiling settings, enables profiling without output and, when
  ## `metrics` is not empty, collects exactly those metrics.
  result.enabled = con.currentSetting("enable_profiling")
  con.execute("PRAGMA enable_profiling='no_output';")
  if metrics.len == 0:
    return
  result.changedMetrics = true
  for chunk in con.execute(
      "SELECT unnest(current_setting('tracked_metrics'))::VARCHAR"):
    let values = chunk.bindAs(0, DuckType.Varchar)
    for i in 0 ..< chunk.len:
      result.metrics.add values[i]
  discard con.execute("SET tracked_metrics = " & listLiteral(metrics) & ";")

proc endProfiling(con: Connection, state: ProfilingState) =
  ## Restores the settings saved by `beginProfiling`.
  if state.changedMetrics:
    con.execute("SET tracked_metrics = " & listLiteral(state.metrics) & ";")
  if state.enabled.len == 0:
    con.execute("PRAGMA disable_profiling;")
  else:
    con.execute("PRAGMA enable_profiling=" & quoted(state.enabled) & ";")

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
  ##
  ## On Nim 2.2.6 and older, a name declared in the block is also declared in
  ## the enclosing scope (a compiler bug in resolving this overload against
  ## the `metrics` one), so two blocks in one scope cannot declare the same
  ## name.
  let profilingState = beginProfiling(con, [])
  try:
    body
  finally:
    endProfiling(con, profilingState)

template withProfiling*(con: Connection, metrics: openArray[string],
                        body: untyped) =
  ## Like `withProfiling`, collecting exactly `metrics`: DuckDB
  ## `tracked_metrics` glob patterns such as `["query.*", "operator.*"]`
  ## (DuckDB collects `["*"]` by default). The earlier selection is restored
  ## afterwards. Needs DuckDB 2.x.
  let profilingState = beginProfiling(con, metrics)
  try:
    body
  finally:
    endProfiling(con, profilingState)

proc profileQuery*(con: Connection, sql: string,
                   metrics: openArray[string] = []): ProfileNode =
  ## Runs `sql` with profiling on, discards its result and returns its
  ## profiling tree; the connection's profiling settings are restored.
  ## `metrics` chooses the collected metrics as in `withProfiling`; empty
  ## keeps DuckDB's selection.
  ##
  ## .. code-block:: nim
  ##   let p = con.profileQuery("SELECT count(*) FROM 'data/*.parquet'")
  ##   echo p                          # one line per operator
  ##   echo p.cpuTime / p.latency      # threads kept busy
  con.withProfiling(metrics):
    discard con.execute(sql)
    result = con.profile

proc explain*(con: Connection, sql: string): string =
  ## The physical plan DuckDB would run for `sql`, as text, without running
  ## it.
  for chunk in con.execute("EXPLAIN " & sql):
    let values = chunk.bindAs(1, DuckType.Varchar)
    for i in 0 ..< chunk.len:
      if result.len > 0:
        result.add '\n'
      result.add values[i]
