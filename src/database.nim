## Database and connection lifecycle.
##
## To use NimDrake, first create a `Database` with `newDatabase`. Pass a file
## path to open (or create) a file-backed database; pass nothing or
## `":memory:"` for an in-memory database (no data is persisted to disk).
## Optional `Config` options apply at creation time, before the first
## connection.
##
## From a `Database` you may `connect` one or more `Connection`s. Connections
## are thread-safe but serialize while a query runs, so for parallel workloads
## open one connection per thread. Optional `Config` options apply at creation
## time, before the first connection.
##
## For a complete example, see the `nimdrake` module docs.
import /[ffi, config, exceptions, types]
import threading/smartptrs


type
  DbObj = object
    handle: duckdbDatabase

  Database* = object ## Owns a DuckDB database handle via a shared pointer.
    p: SharedPtr[DbObj]

  CachedStatement = object
    sql: string
    stmt: Statement

  StatementCacheStats* = object ## Counters of a connection's statement cache
                                ## (see `statementCacheStats`).
    hits*: int      ## Lookups that reused a kept prepared statement.
    misses*: int    ## Lookups that had to prepare the statement (cache on).
    evictions*: int ## Statements dropped to stay within the cache size.
    size*: int      ## Statements kept right now.
    capacity*: int  ## The cache size (`statementCacheSize`).

  ConnObj* = object ## Connection internals; kept exported for FFI accessors.
    handle: duckdbConnection
    db: SharedPtr[DbObj]      # keeps the database alive as long as this connection does
    stmtCache: seq[CachedStatement]
    stmtCacheCap: int
    detachedStmt: CachedStatement # statement possibly still behind a streaming result
    stmtCacheStats: StatementCacheStats

  Connection* = object ## A live connection into a `Database`. Thread-safe but
                       ## serialized while a query runs; prefer one per thread.
    p*: ref ConnObj            # never shared across threads -> stays a plain (fast) ref

  QueryProgress* = object ## Execution progress snapshot from `queryProgress`.
    p: duckdb_query_progress_type

proc rawDbHandle*(con: Connection): duckdb_database {.inline.} =
  ## Underlying database handle of a connection; FFI forwarding.
  con.p.db[].handle

## Hook invoked with the raw database handle just before it is closed; lets
## companion modules (e.g. `table_scan`) clean their registries. Must not raise.
var dbCloseHook*: proc(dbHandle: pointer) {.raises: [].} = nil

proc `=destroy`(obj: var DbObj) =
  if obj.handle != nil:
    if dbCloseHook != nil:
      dbCloseHook(cast[pointer](obj.handle))
    duckdb_close(obj.handle.addr)

proc destroyStatement*(stmt: var Statement) {.inline.} =
  ## Frees a prepared statement and resets `stmt` to an empty handle.
  `=destroy`(stmt)
  wasMoved(stmt)

proc `=destroy`(obj: var ConnObj) =
  obj.stmtCache.setLen(0)
  reset(obj.stmtCache)
  destroyStatement(obj.detachedStmt.stmt)
  obj.detachedStmt.sql.setLen(0)
  if obj.handle != nil:
    duckdb_disconnect(obj.handle.addr)
  reset(obj.db)

# --- Prepared-statement cache ------------------------------------------------

proc takeCachedStatement*(con: Connection, sql: string): Statement =
  ## Removes and returns the cached statement for `sql`, or an empty handle.
  let cache = addr con.p.stmtCache
  for i in 0 ..< cache[].len:
    if cache[][i].sql == sql:
      result = move cache[][i].stmt
      cache[].delete(i)
      inc con.p.stmtCacheStats.hits
      return
  if con.p.stmtCacheCap > 0:
    inc con.p.stmtCacheStats.misses

proc putCachedStatement*(con: Connection, sql: string, stmt: var Statement) =
  ## Clears bindings and stores `stmt` for `sql`; destroys it when caching is
  ## off or clearing bindings fails.
  if cast[ptr duckdbPreparedStatement](stmt) == nil:
    return
  if con.p.stmtCacheCap <= 0 or
      duckdb_clear_bindings(stmt) != enumDuckDbState.Duckdbsuccess:
    destroyStatement(stmt)
    return
  for i in 0 ..< con.p.stmtCache.len:
    if con.p.stmtCache[i].sql == sql:
      con.p.stmtCache.delete(i)
      break
  while con.p.stmtCache.len >= con.p.stmtCacheCap:
    con.p.stmtCache.delete(0)
    inc con.p.stmtCacheStats.evictions
  var entry = CachedStatement(sql: sql, stmt: move stmt)
  con.p.stmtCache.add(move entry)

proc takeDetachedStatement*(
    con: Connection): tuple[sql: string, stmt: Statement] =
  ## Removes the statement left behind by the last streaming execution.
  result.sql = move con.p.detachedStmt.sql
  result.stmt = move con.p.detachedStmt.stmt

proc setDetachedStatement*(con: Connection, sql: string, stmt: var Statement) =
  ## Keeps `stmt` for `sql` out of the cache until the next execution.
  if cast[ptr duckdbPreparedStatement](stmt) == nil:
    return
  if duckdb_clear_bindings(stmt) != enumDuckDbState.Duckdbsuccess:
    destroyStatement(stmt)
    return
  destroyStatement(con.p.detachedStmt.stmt)
  con.p.detachedStmt.sql = sql
  con.p.detachedStmt.stmt = move stmt

proc clearStatementCache*(con: Connection) =
  ## Destroys every prepared statement cached on `con`.
  con.p.stmtCache.setLen(0)
  destroyStatement(con.p.detachedStmt.stmt)
  con.p.detachedStmt.sql.setLen(0)

const DefaultStatementCacheSize* = 32
  ## Prepared statements a new connection keeps (see `statementCacheSize=`).

proc statementCacheSize*(con: Connection): int {.inline.} =
  ## Maximum number of prepared statements kept on this connection; `0` means
  ## the cache is off. New connections start at `DefaultStatementCacheSize`.
  con.p.stmtCacheCap

proc `statementCacheSize=`*(con: Connection, n: int) =
  ## Keeps up to `n` prepared statements on this connection, so running the same
  ## SQL text with arguments again skips parsing and planning: a repeated
  ## parameterized query (`con.all(T, sql, args)`, the `query` DSL) then costs
  ## about what a hand-prepared statement does, instead of about twice as much.
  ## On by default (`DefaultStatementCacheSize`); `0` turns it off; shrinking
  ## drops the least recently used statements first.
  ##
  ## A kept plan can go stale. DuckDB notices changed tables, but a kept plan
  ## can miss: new files matching a glob such as `'logs/*.parquet'`, a
  ## replaced macro, a replaced view that reads no table, `SET VARIABLE`, and
  ## settings that change how SQL is interpreted. Call `clearStatementCache`
  ## after such a change, or set the size to `0` for a connection that depends
  ## on them.
  if n < 0:
    raise newException(ValueError, "statement cache size must be >= 0")
  con.p.stmtCacheCap = n
  while con.p.stmtCache.len > n:
    con.p.stmtCache.delete(0)
    inc con.p.stmtCacheStats.evictions
  if n == 0:
    clearStatementCache(con)

proc statementCacheStats*(con: Connection): StatementCacheStats =
  ## Hit, miss and eviction counts of this connection's statement cache since
  ## it was created (or since `resetStatementCacheStats`), plus its current
  ## size and capacity. Use it to check that a repeated parameterized query
  ## reuses its plan, or whether `statementCacheSize` is too small (evictions
  ## growing with misses). `clearStatementCache` does not count as evictions.
  result = con.p.stmtCacheStats
  result.size = con.p.stmtCache.len
  result.capacity = con.p.stmtCacheCap

proc resetStatementCacheStats*(con: Connection) =
  ## Sets the hit, miss and eviction counts of `statementCacheStats` to zero.
  con.p.stmtCacheStats = StatementCacheStats()

# --- Accessors ----------------------------------------------------------------

proc rawHandle*(db: Database): duckdbDatabase {.inline.} =
  ## Underlying DuckDB handle; `nil` for a moved-from database.
  if db.p.isNil: nil else: db.p[].handle

proc rawHandle*(con: Connection): duckdbConnection {.inline.} =
  ## Underlying DuckDB handle; `nil` for a moved-from connection.
  if con.p.isNil: nil else: con.p.handle

# --- QueryProgress accessors --------------------------------------------------

proc percentage*(q: QueryProgress): float {.inline.} =
  ## Percent of work done: -1.0 when no query is running, otherwise
  ## 0.0..100.0.
  q.p.percentage.float

proc rowsProcessed*(q: QueryProgress): uint64 {.inline.} =
  ## Rows processed so far by the running query.
  q.p.rows_processed

proc totalRows*(q: QueryProgress): uint64 {.inline.} =
  ## Rows the running query will process in total.
  q.p.total_rows_to_process

# --- Database construction / open-n-create -----------------------------------

proc newDatabase*(path: string = ":memory:", config: Config = Config()): Database =
  ## Create or open a DuckDB database.
  ##
  ## If called with no arguments or with `":memory:"`, an in-memory database is
  ## created (no data persisted to disk). If called with a file path, that
  ## database file is opened (or created if it does not exist). An optional
  ## `Config` can be passed to configure the database engine before startup.
  runnableExamples:
    let db = newDatabase()
    let conn = db.connect()
    assert conn.rawHandle != nil

  var h: duckdbDatabase
  var err: cstring = nil
  let st = duckdbOpenExt(path.cstring, h.addr, config.rawHandle, err.addr)
  if st != enumDuckDbState.Duckdbsuccess:
    let msg = if err.isNil: "Failed to open database" else: $err
    if not err.isNil: duckdbFree(cast[pointer](err))
    raise newException(OperationError, msg)
  result = Database(p: newSharedPtr(DbObj(handle: h)))

proc newDatabase*(config: Config): Database {.inline.} =
  ## Create an in-memory database with the given configuration.
  runnableExamples:
    import std/tables
    let conf = newConfig({"threads": "3"}.toTable)
    let db = newDatabase(conf)
    let conn = db.connect()
    assert conn.rawHandle != nil

  newDatabase(":memory:", config)

# --- Connections --------------------------------------------------------------

proc connect*(db: Database): Connection =
  ## Create one or many Connections from a single Database. While individual
  ## connections are thread-safe, they will be locked during querying.
  runnableExamples:
    let db = newDatabase()
    let conn = db.connect()
    let conn2 = db.connect()
    assert conn.rawHandle != nil
    assert conn2.rawHandle != nil

  result = Connection(p: new(ref ConnObj))
  result.p.db = db.p              # atomic-refcounted copy: safe from any thread
  result.p.stmtCacheCap = DefaultStatementCacheSize
  check(
    duckdbConnect(db.p[].handle, result.p.handle.addr),
    "Failed to connect to database",
  )

# --- Query progress -----------------------------------------------------------

proc queryProgress*(con: Connection): QueryProgress {.inline.} =
  ## Returns the current progress of the execution engine.
  ## `percentage` is -1.0 when idle, otherwise between 0.0 and 1.0.
  runnableExamples:
    let db = newDatabase()
    let conn = db.connect()
    let progress = conn.queryProgress()
    assert progress.percentage <= 0.0

  QueryProgress(p: duckdbQueryProgress(con.p.handle))

proc interrupt*(con: Connection) {.inline.} =
  ## Interrupt all pending operations on this connection.

  duckdbInterrupt(con.p.handle)

template withConnection*(db: Database, name, body) =
  ## Opens a connection to `db`, binds it to `name`, and runs `body`. The
  ## connection is disconnected when the block exits, normally or by an
  ## exception. Intended for thread workers, which should each open their own
  ## connection:
  ##
  ## .. code-block:: nim
  ##   db.withConnection(con):
  ##     echo con.execute("SELECT 42")
  block:
    let name = db.connect()
    body
