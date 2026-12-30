## Register in-memory Nim data as queryable DuckDB views.
##
## `conn.register(myDataSource)` exposes any `TableSource` (a type providing
## `columns`, `cardinality`, and `newFiller`) as a view backed by a registered
## table function, so Nim objects are scannable from SQL directly:
##
## .. code-block:: nim
##
##    conn.register(myTable)            # view name = variable name
##    conn.register(q, name = "t")      # or an explicit name
##    for chunk in conn.execute("SELECT * FROM myTable WHERE ..."):
##      ...
##
## The scan is re-runnable and thread-safe: each scan re-invokes the source's
## `newFiller`, and the registered view delegates to the shared `nim_tbl_scan`
## table function registered once per database.
##
## .. note:: `QResult[Streaming]` can be registered too, but it is consumed
##   (eagerly materialized) first, so it is a snapshot rather than a live view.
##
## Exceptions raised while filling (including `Defect`s when built with the
## default `--panics:off`; `--panics:on` still aborts) surface as `OperationError`.
import std/[tables, strformat, locks, macros, sets, atomics]
import /[ffi, database, types, qresult, table_functions, query, seq_source, exceptions]

# ---------------------------------------------------------------------------
# Kinds supported at bind time.
# ---------------------------------------------------------------------------

const TableScanSupportedKinds* = { ## `DuckType` kinds a registered source may
  ## expose as columns; anything else is rejected at bind time with a clear error.
  DuckType.Boolean,
  DuckType.TinyInt, DuckType.SmallInt, DuckType.Integer, DuckType.BigInt,
  DuckType.UTinyInt, DuckType.USmallInt, DuckType.UInteger, DuckType.UBigInt,
  DuckType.Float, DuckType.Double,
  DuckType.Timestamp, DuckType.Date, DuckType.Time, DuckType.Interval,
  DuckType.HugeInt, DuckType.Varchar, DuckType.Blob, DuckType.Decimal,
  DuckType.TimestampS, DuckType.TimestampMs, DuckType.TimestampNs,
  DuckType.Enum, DuckType.UUID, DuckType.Bit, DuckType.TimeTz,
  DuckType.TimestampTz, DuckType.TimestampTzNs, DuckType.UHugeInt,
  DuckType.List,
}

# ---------------------------------------------------------------------------
# Registry types
# ---------------------------------------------------------------------------

const MorselRows = 122_880

type
  FillerFactory = proc(): FillFn {.closure, gcsafe.}
  RangeFillerFactory = proc(projectedIds: seq[int]): RangeFillFn
    {.closure, gcsafe.}

  RegistryEntry = ref object
    columns: seq[Column]
    cardinality: Cardinality
    makeFiller: FillerFactory
    makeProjectedFiller: ProjectedFillFactory
    makeRangeFiller: RangeFillerFactory

  ScanRegistry = ref object of RootObj
    ## One per database (keyed by `rawDbHandle` in `extraDataRegistry`).
    ## Carries the registered name -> entry table shared by every connection
    ## on that database, plus the set of connections that already registered
    ## the `nim_tbl_scan` function.
    data: Table[string, RegistryEntry]
    registeredCons: HashSet[pointer]

  InitData = object
    ## The per-scan fill closure, boxed so it can live in DuckDB's init-data
    ## slot. Shared storage avoids transferring an ORC-managed ref between
    ## DuckDB's init and destruction threads.
    fill: FillFn
    ## Parallel scans: range filler, row count and the shared morsel counter.
    rangeFill: RangeFillFn
    rowCount: int
    nextRow: Atomic[int]

  LocalInitData = object
    ## Per-thread chunk cursor inside the currently claimed morsel.
    cursor: int
    endRow: int

proc legacyProjectedFiller(
    entry: RegistryEntry, projectedIds: seq[int]): FillFn =
  ## Adapts a legacy full-schema filler to a projected output chunk. The
  ## temporary full chunk keeps old sources source-compatible while the output
  ## vectors reference only the requested positions.
  let makeLegacy = entry.makeFiller
  let columns = entry.columns
  # Create the legacy filler once per scan: it owns the scan cursor, so a fresh
  # filler per chunk would replay the first chunk forever.
  let fullFiller = makeLegacy()
  result = proc(chunk: duckdb_data_chunk): int {.closure, gcsafe.} =
    var types = newSeq[duckdb_logical_type](columns.len)
    for i, column in columns:
      types[i] = column.ltype.handle
    let fullChunk = duckdb_create_data_chunk(
      if types.len == 0: nil else: cast[ptr duckdb_logical_type](types[0].addr),
      types.len.idx_t)
    defer: duckdb_destroy_data_chunk(fullChunk.addr)
    let n = fullFiller(fullChunk)
    for outputIndex, sourceIndex in projectedIds:
      duckdb_vector_reference_vector(
        duckdb_data_chunk_get_vector(chunk, outputIndex.idx_t),
        duckdb_data_chunk_get_vector(fullChunk, sourceIndex.idx_t))
    n

# ---------------------------------------------------------------------------
# TableSource concept — structural type for register()-able sources.
#
# A conforming type must provide these three free procs:
#   columns(s): seq[Column]
#   cardinality(s): Cardinality
#   newFiller(s): FillFn

type
  TableSource* = concept s ## Anything `register` can back a view with. Must
    ## provide three free procs:
    ##
    ## - `columns(s): seq[Column]` — the result schema;
    ## - `cardinality(s): Cardinality` — a row-count estimate;
    ## - `newFiller(s): FillFn` — a closure producing the scan chunks.
    mixin columns, cardinality, newFiller
    columns(s) is seq[Column]
    cardinality(s) is Cardinality
    newFiller(s) is FillFn

var
  extraDataRegistry: Table[pointer, ScanRegistry]
  scanLock: Lock

scanLock.initLock()

# ---------------------------------------------------------------------------
# Table function callbacks
# ---------------------------------------------------------------------------

proc scanBind(info: BindInfo) {.cdecl.} =
  try:
    let tf = cast[ptr TableFunctionBase](duckdb_bind_get_extra_info(info.handle))
    let registry = cast[ScanRegistry](cast[pointer](tf.extraData))

    let val = info.getParameter(0)
    let cs = duckdb_get_varchar(val)
    let name = $cs
    duckdb_free(cast[pointer](cs))
    duckdb_destroy_value(val.addr)

    scanLock.acquire()
    let entry = registry.data.getOrDefault(name)
    scanLock.release()
    if entry.isNil:
      info.setError(fmt"nim_tbl_scan: table '{name}' not found")
      return

    for col in entry.columns:
      if col.kind notin TableScanSupportedKinds:
        info.setError(
          fmt"nim_tbl_scan: column '{col.name}' has unsupported type {col.kind}")
        return
      info.addResultColumn(col.name, col.ltype)

    # Cardinality is the only planner hint the v1 C API lets a table function
    # give. Without column statistics DuckDB plans this scan worse than a
    # native table: no string compression before GROUP BY
    # (`compressed_materialization.cpp:786-794` needs a max string length),
    # generic `sum` instead of `sum_no_overflow`, and a group estimate of
    # "every row distinct". Measured on TPC-H lineitem (300k rows, GROUP BY a
    # 7-value VARCHAR): the missing stats cost ~0.45 ms per query; with the
    # columnar seq snapshot (P17) that is most of what remains (3.84 vs
    # 3.56 ms for the native table).
    #
    # Future (DuckDB >= 2.1, unstable): the v2 C API has a stats callback,
    # `duckdb_v2_table_function_set_stats_callback` (duckdb_v2.h:20720),
    # wired to `TableFunction::statistics_extended`
    # (capi_v2_func_table.cpp:531-552, 778-779). There, per column,
    # `duckdb_v2_stats_set_value` (duckdb_v2.h:9405) takes a struct such as
    # {min, max, max_string_length, has_unicode, approx_unique, has_null}
    # (parsed in string_stats.cpp:935-941, base_statistics.cpp:550). For a
    # seq source this means one pass over the snapshot at bind; bounds must
    # be exact or a superset, or query results are wrong. `sum_no_overflow`
    # also needs an exact cardinality (sum.cpp:23-29). Blocker: the v2 API
    # registers functions on v2 connections and has no bridge from v1
    # `duckdb_connection` handles, so this needs a v2 port, not a patch here.
    # DuckDB 2.0.1 has the callback but can only set nullness, which helps
    # none of the three. Today's workaround is a Nim `enum` field (ENUM
    # column, perfect-hash GROUP BY with no stats): see seq_source.nim.
    case entry.cardinality.kind
    of ckKnown:
      info.setCardinality(entry.cardinality.count, entry.cardinality.isExact)
    of ckUnknown:
      ## -1 is DuckDB's convention for "unknown cardinality".
      info.setCardinality(-1, false)

    # The entry is also held by `ScanRegistry.data` until the database closes;
    # this reference only lives as long as DuckDB's bind data.
    info.setBindData(entry)
  except Exception as e:
    info.setError(callbackErrorMsg(e))

proc scanInit(info: InitInfo) {.cdecl.} =
  try:
    let entry = cast[RegistryEntry](info.getBindData())
    let projectedCount = info.columnCount
    var projectedIds = newSeq[int](projectedCount)
    for i in 0 ..< projectedCount:
      projectedIds[i] = info.columnIndex(i)
    if entry.makeRangeFiller != nil and entry.cardinality.kind == ckKnown:
      let rowCount = entry.cardinality.count
      info.setMaxThreads(max(1, (rowCount + MorselRows - 1) div MorselRows))
      var rangeFill = entry.makeRangeFiller(projectedIds)
      info.setInitData(InitData(rangeFill: move(rangeFill), rowCount: rowCount))
    else:
      var fill =
        if entry.makeProjectedFiller != nil:
          entry.makeProjectedFiller(projectedIds)
        elif projectedCount == entry.columns.len:
          entry.makeFiller()
        else:
          legacyProjectedFiller(entry, projectedIds)
      info.setInitData(InitData(fill: move(fill)))
  except Exception as e:
    info.setError(callbackErrorMsg(e))

proc scanLocalInit(info: InitInfo) {.cdecl.} =
  try:
    let entry = cast[RegistryEntry](info.getBindData())
    if entry.makeRangeFiller != nil and entry.cardinality.kind == ckKnown:
      info.setInitData(LocalInitData())
  except Exception as e:
    info.setError(callbackErrorMsg(e))

proc scanMain(info: FunctionInfo, rawChunk: duckdb_data_chunk) {.cdecl.} =
  var n = 0
  try:
    let initData = cast[ptr InitData](info.getInitData())
    if initData[].rangeFill != nil:
      # Borrow the closure environment on the DuckDB worker thread; see the
      # fill branch below.
      var rangeFill {.cursor.} = initData[].rangeFill
      let local = cast[ptr LocalInitData](info.getLocalInitData())
      if local[].cursor >= local[].endRow:
        let first = initData[].nextRow.fetchAdd(MorselRows)
        if first < initData[].rowCount:
          local[].cursor = first
          local[].endRow = min(first + MorselRows, initData[].rowCount)
      if local[].cursor < local[].endRow:
        let last = min(local[].cursor + VECTOR_SIZE, local[].endRow)
        n = rangeFill(rawChunk, local[].cursor, last)
        local[].cursor = last
    else:
      # Borrow the closure environment on the DuckDB worker thread. An owning
      # copy would register an ORC cycle root on this thread and unregister it
      # on the Nim thread when DuckDB destroys the init data.
      var fill {.cursor.} = initData[].fill
      n = fill(rawChunk)
  except Exception as e:
    # Never let a Nim exception cross the C callback boundary: report it as a
    # DuckDB error so the query fails cleanly.
    info.setError(callbackErrorMsg(e))
  duckdb_data_chunk_set_size(rawChunk, n.idx_t)

# ---------------------------------------------------------------------------
# Per-DB registration — shared ScanRegistry per database, function per connection
# ---------------------------------------------------------------------------

proc isNimTableScanRegistered(con: Connection): bool =
  ## One-row probe of the connection's catalog. `duckdb_functions()` is
  ## per-connection, so visibility matches exactly what `con.register`
  ## would target. Returns true if `nim_tbl_scan` already exists.
  let qr = con.execute(
    "SELECT 1 FROM duckdb_functions() WHERE function_name = 'nim_tbl_scan' LIMIT 1")
  result = qr.len > 0

proc ensureRegistered(con: Connection): ScanRegistry =
  let dbKey = cast[pointer](con.rawDbHandle)
  scanLock.acquire()
  if dbKey in extraDataRegistry:
    result = extraDataRegistry[dbKey]
    scanLock.release()
  else:
    result = ScanRegistry(data: initTable[string, RegistryEntry]())
    extraDataRegistry[dbKey] = result
    scanLock.release()

  # The `duckdb_functions()` probe is a catalog scan; only run it once per
  # connection. A stale `true` after disconnect + handle reuse is possible
  # (the per-connection catalog entry no longer exists) — accepted.
  scanLock.acquire()
  let alreadyRegistered = con.rawHandle in result.registeredCons
  scanLock.release()
  if not alreadyRegistered and not isNimTableScanRegistered(con):
    let tf = newTableFunction(
      name = "nim_tbl_scan",
      parameters = @[newLogicalType(DuckType.Varchar)],
      bindProc = scanBind,
      initProc = scanInit,
      initLocalProc = scanLocalInit,
       mainProc = scanMain,
       extraData = result,
       projectionPushdown = true,
     )
    con.register(tf)
    scanLock.acquire()
    result.registeredCons.incl(con.rawHandle)
    scanLock.release()

# ---------------------------------------------------------------------------
# Database close hook — clean up the registry entry when a DB is destroyed
# ---------------------------------------------------------------------------

database.dbCloseHook = proc(dbKey: pointer) {.raises: [].} =
  scanLock.acquire()
  extraDataRegistry.del(dbKey)
  scanLock.release()

# ---------------------------------------------------------------------------
# SQL helpers — quoting identifiers and literals
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# registerEntry — internal: low-level snapshot of a source
# ---------------------------------------------------------------------------

proc registerEntry(
    con: Connection, name: string,
    columns: seq[Column], card: Cardinality,
    makeFiller: FillerFactory,
    makeProjectedFiller: ProjectedFillFactory = nil,
    makeRangeFiller: RangeFillerFactory = nil
) =
  let extra = ensureRegistered(con)
  let entry = RegistryEntry(
    columns: columns, cardinality: card, makeFiller: makeFiller,
    makeProjectedFiller: makeProjectedFiller,
    makeRangeFiller: makeRangeFiller)
  scanLock.acquire()
  try:
    extra.data[name] = entry
  finally:
    scanLock.release()
  # Single-allocation SQL composition for the view. The identifier and the
  # literal string are the same `name` (already validated by the lookup above),
  # so both quote passes share one escaped form.
  var sql = newStringOfCap(64 + 4 * name.len)
  sql.add "CREATE OR REPLACE VIEW \""
  for c in name:
    if c == '"': sql.add "\"\""
    else: sql.add c
  sql.add "\" AS SELECT * FROM nim_tbl_scan('"
  for c in name:
    if c == '\'': sql.add "''"
    else: sql.add c
  sql.add "')"
  con.execute(sql)

# ---------------------------------------------------------------------------
# registerImpl — generic (any TableSource) + specific QResult[Streaming]
# ---------------------------------------------------------------------------

proc registerImpl*[S: TableSource](
    con: Connection, name: string, source: sink S
) =
  ## Register any source that satisfies the `TableSource` concept.
  ## The concept (defined in qresult.nim) requires:
  ##   columns(s): ``seq[Column]``,  cardinality(s): Cardinality,  newFiller(s): FillFn
  ## Sources that also define `newProjectedFiller(s, ids)` get projection-aware
  ## scans; the rest fall back to the `legacyProjectedFiller` adapter.
  mixin columns, cardinality, newFiller, newProjectedFiller
  when compiles(source.newProjectedFiller(@[])):
    let src = source
    registerEntry(con, name, src.columns, src.cardinality,
      proc(): FillFn {.closure, gcsafe.} = src.newFiller,
      proc(projectedIds: seq[int]): FillFn {.closure, gcsafe.} =
        src.newProjectedFiller(projectedIds))
  else:
    registerEntry(con, name, source.columns, source.cardinality,
      proc(): FillFn {.closure, gcsafe.} = source.newFiller)

proc registerImpl*(con: Connection, name: string,
    source: sink QResult[Materialized]) =
  ## Registers a materialized QResult with projection-aware vector replay.
  let q = source
  registerEntry(con, name, q.meta.columns, knownCardinality(q.rlen),
    proc(): FillFn {.closure, gcsafe.} = q.newFiller,
    proc(projectedIds: seq[int]): FillFn {.closure, gcsafe.} =
      q.newProjectedFiller(projectedIds))

proc registerImpl*(con: Connection, name: string, source: sink QResult[Streaming]) =
  ## Register a streaming result by eagerly materializing it first.
  ## After this call `source` is consumed; the registered view is
  ## fully re-scannable and thread-safe.
  let mat = materialize(source)
  registerImpl(con, name, mat)

proc registerImpl*(con: Connection, name: string, source: var QResult[Streaming]) =
  ## Consumes a named streaming result by moving it into `registerImpl`; after
  ## the call `source` is moved-from. Equivalent to `registerImpl(con, name,
  ## move source)`.
  registerImpl(con, name, move source)

proc registerSeqSourceImpl[T: object](
    con: Connection, name: string, source: SeqSource[T]) =
  ## Registers a snapshot of a `seq[T]` with projection-aware filling.
  let s = source
  registerEntry(con, name, s.columns, s.cardinality,
    proc(): FillFn {.closure, gcsafe.} = s.newFiller,
    proc(projectedIds: seq[int]): FillFn {.closure, gcsafe.} =
      s.newProjectedFiller(projectedIds),
    proc(projectedIds: seq[int]): RangeFillFn {.closure, gcsafe.} =
      s.newRangeProjectedFiller(projectedIds))

# ---------------------------------------------------------------------------
# register macro — deduce name from variable, overridable via `name=`
# ---------------------------------------------------------------------------

macro register*(con: Connection, source: typed, name: static string = ""): untyped =
  ## Register a `TableSource` as a DuckDB view.
  ##
  ## The view name is deduced from the `source` variable name, or
  ## overridden via `name = "..."`. Non-identifier expressions
  ## (e.g., `conn.execute(...)`) require an explicit `name` parameter.
  ##
  ## .. code-block:: nim
  ##   conn.register(myTable)               # → name = "myTable"
  ##   conn.register(q, name = "t")          # → name = "t"
  ##   conn.register(conn.execute("..."), name = "src")  # explicit
  let nm = if name.len > 0:
      name
    elif source.kind in {nnkIdent, nnkSym}:
      $source
    else:
      error("register: cannot deduce a name from this expression; pass name= explicitly", source)

  # `seq[T]` where `T` is a plain object: build a snapshot `SeqSource` over
  # `T`'s fields. Other sources keep the existing `TableSource` path.
  let srcTy = source.getTypeInst
  if srcTy.kind == nnkBracketExpr and srcTy.len == 2 and
      srcTy[0].kind in {nnkSym, nnkIdent} and srcTy[0].strVal == "seq":
    let elemTy = newCall(bindSym"typeof",
      newTree(nnkBracketExpr, source, newLit 0))
    let whenStmt = nnkWhenStmt.newTree(
      nnkElifBranch.newTree(
        newCall(bindSym"isSeqObjectElement", elemTy),
        newStmtList(newCall(bindSym"registerSeqSourceImpl", con, newLit(nm),
          newCall(bindSym"toSeqSource", source)))),
      nnkElse.newTree(newStmtList(
        newCall(bindSym"registerImpl", con, newLit(nm), source))))
    return whenStmt
  if srcTy.kind == nnkBracketExpr and srcTy.len == 2 and
      srcTy[0].kind in {nnkSym, nnkIdent} and srcTy[0].strVal == "SeqSource":
    return newCall(bindSym"registerSeqSourceImpl", con, newLit(nm), source)
  result = newCall(bindSym"registerImpl", con, newLit(nm), source)
