## Prepared statements, typed parameter binding, and the bulk-insert
## appender API.
##
## Everything here executes against a `Connection` from the `database` module.
## Pick an execution strategy per query:
##
## - `execute` — raw SQL, materialized result.
## - `executeStreaming` — row-at-a-time result from a prepared statement;
##   required for large result sets.
## - `executeMaterialized` — prepared statement execution with all rows in
##   memory; use for DML (`INSERT`/`UPDATE`/`DELETE`) which never stream.
## - `newPendingResult` / `newPendingStreamingResult` + `step` — pause and
##   resume query work; lets a UI thread stay responsive.
##
## Parameters are bound positionally (``?``), by number (``$1``), or by name
## (``$name``). `bindVal` types the parameters at compile time; unknown
## parameters, the wrong count, or NULL handling use `Option[T]`,
## `bindNull`, or passable runtime values (`NimValue`, `JsonNode`,
## `DecimalType`, `Uuid`).
##
## For bulk inserts, `newAppender` hands out an `Appender` that buffers rows
## on an existing table. Call `flush` / `close` to commit rows explicitly.
## DuckDB may finalize pending rows when it destroys the native handle.
## `appendRows` wraps the whole lifecycle for a `seq` of rows.
##
## .. note:: A `Statement`, `PendingQueryResult`, and `Appender` each own a
##   DuckDB handle and must never outlive their `Connection`. Copying an
##   `Appender` is a compile error.
import std/[strformat, strutils, times, options, json, tables, macros]
import /[ffi, types, database, qresult, codec, nested, catalog, exceptions, field_writers,
    field_pragmas, stats]

runnableExamples:
  import std/sequtils
  import nimdrake

  let conn = newDatabase().connect()

  # Prepared statements: inspect params, bind by name, then execute.
  conn.execute("CREATE TABLE people (name VARCHAR, age INTEGER);")
  var stmt = conn.newStatement("SELECT age FROM people WHERE name = $name;")
  doAssert stmt.parameters.toSeq.len == 1
  doAssert stmt.bindVal(stmt.bindParameter("name"), "drake") == DuckDBSuccess
  conn.executeMaterialized("INSERT INTO people VALUES (?, ?);", ("drake", 42))
  for chunk in conn.execute("SELECT * FROM people;"):
    for name in chunk.bindAs(0, DuckType.Varchar):
      doAssert name == "drake"
    for age in chunk.bindAs(1, DuckType.Integer):
      doAssert age == 42

  # Bulk insert via the appender: `some`/`none` map to value/SQL NULL.
  conn.execute("CREATE TABLE ages (age INTEGER);")
  conn.appendRows("ages", @[@[some(36)], @[some(104)], @[none(int)]])

proc takeCString(str: cstring): string {.inline.} =
  ## Takes ownership of a DuckDB-allocated cstring and returns a Nim string.
  result = $str
  duckdb_free(str)

type
  Query* = distinct string ## Untrusted SQL text; prepared via `newStatement`.
  Values = (tuple or object)
  Appender* = distinct ptr duckdbAppender ## Owns a DuckDB appender handle.
                                         ## Single-use: copy/dup is a compile
                                         ## error and `=destroy` does not flush.
  AppenderColumn* = object ## Column metadata reported by `columns` on an `Appender`.
    idx*: int
    tpy*: LogicalType

  Parameter* = object ## A prepared-statement placeholder, from `parameters`.
    name*: string
    idx*: int
    tpy*: DuckType

  PendingState* {.pure.} = enum ## Outcome of one `step` on a pending query.
    Ready          ## Execution is done; collect the result with `executeStreaming`.
    NotReady       ## Work remains; call `step` again.
    Error          ## The pending query failed; see `error`.
    NoTasksAvailable ## Not done, but no task is free right now (other
                     ## threads are busy); call `step` again later.

converter toBase*(a: ptr Appender): ptr duckdbappender =
  ## Adapts an `Appender` to the underlying duckdb handle for FFI calls.
  cast[ptr duckdbappender](a)

converter toBase*(a: Appender): duckdbappender =
  ## Adapts an `Appender` to the underlying duckdb handle for FFI calls.
  cast[duckdbappender](a)

converter toBase*(q: Query): cstring =
  ## Exposes the raw SQL text of a `Query`; prefer the `exec*` procs.
  q.cstring

converter toBase*(s: string): Query =
  ## Lets any `string` be passed where a `Query` is expected.
  Query(s)

proc `=destroy`*(appender: Appender) =
  ## Frees the DuckDB appender handle. Call `flush` or `close` explicitly;
  ## finalization of pending rows is delegated to DuckDB.
  if cast[ptr duckdbAppender](appender) != nil:
    discard duckdbAppenderDestroy(appender.addr)

## Appender is move-only: copying would double-free the DuckDB handle.
proc `=dup`*(appender: Appender): Appender {.error.}

## Appender is move-only: copying would double-free the DuckDB handle.
proc `=copy`*(dest: var Appender, source: Appender) {.error.}

proc `=wasMoved`*(appender: var Appender) =
  appender = Appender(nil)

# ---------------------------------------------------------------------------
# Error-handling helpers
# ---------------------------------------------------------------------------

template checkResult(operation: untyped, raw: var duckdb_result, what: string) =
  if operation:
    let msg = $duckdb_result_error(raw.addr)
    duckdb_destroy_result(raw.addr)
    raise newException(OperationError, what & ": " & msg)

template checkAppender(operation: untyped, app: Appender, what: string) =
  if operation:
    let msg = $duckdb_appender_error(app)
    raise newException(OperationError, what & ": " & msg)

# ---------------------------------------------------------------------------
# Prepared statements
# ---------------------------------------------------------------------------

proc newStatement*(con: Connection, query: Query): Statement =
  ## Prepares `query` against `con` and returns the reusable `Statement`.
  ## Raises `OperationError` if the SQL is invalid or uses an unsupported
  ## feature; nothing is executed until you call one of the `execute*` procs.
  result = Statement(nil)
  let error = statsTimedValue(prepare,
    duckdbPrepare(con.rawHandle, query, result.addr))
  if error:
    let errorMessage = duckdb_prepare_error(result)
    raise newException(OperationError, $errorMessage)

iterator parameters*(statement: Statement): Parameter =
  ## Yields the `Parameter`s of a prepared statement: one per placeholder,
  ## in 1-based `idx` order. `?` becomes the auto-incremented number,
  ## `$n` keeps its number, and `$name` keeps its name.
  ##
  ## .. note:: Not every client supports every syntax; e.g. the JDBC client
  ##   only supports `?`. Use the iterator to validate your statements once
  ##   up-front instead of guessing indexes.
  let nParams = duckdb_nparams(statement)
  for idx in 1 .. nParams:
    yield Parameter(
      name: takeCString(duckdb_parameter_name(statement, idx)),
      idx: idx.int,
      tpy: toDuckType(duckdb_param_type(statement, idx)),
    )

proc bindParameter*(statement: Statement, name: string): int =
  ## Returns the 1-based index of the named parameter `name` — the value
  ## `stmt.bindVal(stmt.bindParameter(name), val)` is a shortcut for binding
  ## by name. Raises if `name` is not a declared parameter.
  var parameterIndex = 0.idx_t
  check(
    duckdbBindParameterIndex(statement, parameterIndex.addr, name.cstring),
    fmt"Failed to bind parameter {name}",
  )
  return parameterIndex.int

# ---------------------------------------------------------------------------
# bindVal — typed parameter binding
# ---------------------------------------------------------------------------

template bindVal*(statement: Statement, i: int, val: bool): DuckState =
  ## Binds a bool value to the prepared statement at the specified index.
  duckdbBindBoolean(statement, i.idx_t, val)

template bindVal*(statement: Statement, i: int, val: seq[byte]): DuckState =
  ## Binds a blob value to the prepared statement at the specified index.
  if val.len == 0:
    duckdbBindBlob(statement, i.idx_t, nil, 0)
  else:
    duckdbBindBlob(statement, i.idx_t, cast[pointer](addr val[0]),
      len(val).idx_t)

template bindNull*(statement: Statement, i: int): DuckState =
  ## Binds a NULL value to the prepared statement at the specified index.
  duckdb_bind_null(statement, i.idx_t)

template bindVal*(statement: Statement, i: int, val: int8): DuckState =
  ## Binds an int8_t value to the prepared statement at the specified index.
  duckdb_bind_int8(statement, i.idx_t, val)

template bindVal*(statement: Statement, i: int, val: int16): DuckState =
  ## Binds an int16_t value to the prepared statement at the specified index.
  duckdb_bind_int16(statement, i.idx_t, val)

template bindVal*(statement: Statement, i: int, val: int32): DuckState =
  ## Binds an int32_t value to the prepared statement at the specified index.
  duckdb_bind_int32(statement, i.idx_t, val)

template bindVal*(statement: Statement, i: int, val: int64): DuckState =
  ## Binds an int64_t value to the prepared statement at the specified index.
  duckdb_bind_int64(statement, i.idx_t, val)

template bindVal*(statement: Statement, i: int, val: int): DuckState =
  ## Binds an int value to the prepared statement at the specified index (converted to int64).
  duckdb_bind_int64(statement, i.idx_t, int64(val))

template bindVal*(statement: Statement, i: int, val: uint8): DuckState =
  ## Binds an uint8_t value to the prepared statement at the specified index.
  duckdb_bind_uint8(statement, i.idx_t, val)

template bindVal*(statement: Statement, i: int, val: uint16): DuckState =
  ## Binds an uint16_t value to the prepared statement at the specified index.
  duckdb_bind_uint16(statement, i.idx_t, val)

template bindVal*(statement: Statement, i: int, val: uint32): DuckState =
  ## Binds an uint32_t value to the prepared statement at the specified index.
  duckdb_bind_uint32(statement, i.idx_t, val)

template bindVal*(statement: Statement, i: int, val: uint64): DuckState =
  ## Binds an uint64_t value to the prepared statement at the specified index.
  duckdb_bind_uint64(statement, i.idx_t, val)

template bindVal*(statement: Statement, i: int, val: float32): DuckState =
  ## Binds a float value to the prepared statement at the specified index.
  duckdb_bind_float(statement, i.idx_t, val)

template bindVal*(statement: Statement, i: int, val: float64): DuckState =
  ## Binds a double value to the prepared statement at the specified index.
  duckdb_bind_double(statement, i.idx_t, val)

template bindVal*(statement: Statement, i: int, val: string): DuckState =
  ## Binds a varchar value to the prepared statement at the specified index.
  ## Embedded NUL bytes are preserved via the length-taking API.
  duckdb_bind_varchar_length(statement, i.idx_t, val.cstring, val.len.idx_t)

template bindVal*(statement: Statement, i: int, val: Int128): DuckState =
  ## Binds a HugeInt value to the prepared statement at the specified index.
  duckdb_bind_hugeint(statement, i.idx_t, val.toHugeInt)

template bindVal*(statement: Statement, i: int, val: UInt128): DuckState =
  ## Binds an unsigned HugeInt value to the prepared statement at the specified index.
  duckdb_bind_uhugeint(statement, i.idx_t, val.toUHugeInt)

template bindVal*(statement: Statement, i: int, val: Timestamp): DuckState =
  ## Binds a Timestamp value to the prepared statement at the specified index.
  ## Raises `ValueError` for an uninitialized `Timestamp`.
  block:
    let v = val
    requireInitialized(DateTime(v),
      "bindVal: cannot bind an uninitialized DateTime/Timestamp value")
    duckdb_bind_timestamp(statement, i.idx_t, v.toTimestamp)

template bindVal*(statement: Statement, i: int, val: DateTime): DuckState =
  ## Binds a Datetime value to the prepared statement at the specified index
  ## as a TIMESTAMP (time-of-day preserved). Raises `ValueError` for an
  ## uninitialized `DateTime`.
  block:
    let v = val
    requireInitialized(v,
      "bindVal: cannot bind an uninitialized DateTime/Timestamp value")
    duckdb_bind_timestamp(statement, i.idx_t, Timestamp(v).toTimestamp)

template bindVal*(statement: Statement, i: int, val: Time): DuckState =
  ## Binds a Time value to the prepared statement at the specified index.
  duckdb_bind_time(statement, i.idx_t, val.toTime)

template bindVal*(statement: Statement, i: int, val: TimeInterval): DuckState =
  ## Binds a TimeInterval value to the prepared statement at the specified index.
  duckdb_bind_interval(statement, i.idx_t, val.toInterval)

template bindVal*(statement: Statement, i: int, val: NimValue): DuckState =
  ## Binds a NimValue to the prepared statement at the specified index.
  block:
    let parameterType = duckdb_param_logical_type(statement.rawHandle, i.idx_t)
    if parameterType == nil:
      let duckVal = val.toDuckValue
      defer: duckdb_destroy_value(duckVal.addr)
      duckdb_bind_value(statement, i.idx_t, duckVal)
    else:
      let logicalType = newLogicalType(parameterType)
      let duckVal = val.toDuckValue(logicalType)
      if duckVal == nil:
        raise newException(ValueError,
          "schema-driven NimValue conversion returned an invalid value")
      defer: duckdb_destroy_value(duckVal.addr)
      duckdb_bind_value(statement, i.idx_t, duckVal)

template bindVal*[T](statement: Statement, i: int, val: Option[T]): DuckState =
  ## Binds an `Option[T]`: `some(v)` binds `v` via the matching `bindVal`
  ## overload for `T`; `none(T)` binds NULL.
  if val.isSome: statement.bindVal(i, val.get)
  else: statement.bindNull(i)

template bindVal*(statement: Statement, i: int, val: JsonNode): DuckState =
  ## Binds a `JsonNode` as its `$`-stringified JSON text via VARCHAR; DuckDB
  ## coerces it back to a JSON column on bind. Native `duckdb_bind_json` is
  ## not in this libduckdb version.
  duckdb_bind_varchar(statement, i.idx_t, ($val).cstring)

template bindVal*(statement: Statement, i: int, val: DecimalType): DuckState =
  ## Binds a `DecimalType` as its `$`-stringified text via VARCHAR; DuckDB
  ## coerces it back to the column's DECIMAL scale on bind.
  duckdb_bind_varchar(statement, i.idx_t, ($val).cstring)

template bindVal*(statement: Statement, i: int, val: Uuid): DuckState =
  ## Binds a `Uuid` as its canonical hyphenated string via VARCHAR; DuckDB
  ## coerces it back to a UUID column on bind. (`duckdb_bind_uuid` is not
  ## in this libduckdb version.)
  duckdb_bind_varchar(statement, i.idx_t, ($val).cstring)

# ---------------------------------------------------------------------------
# Appender templates
# ---------------------------------------------------------------------------

template append*(appender: Appender, val: bool): untyped =
  ## Appends a bool value to the appender.
  checkAppender(duckdb_append_bool(appender, val),
    appender, "Failed to append bool value: " & $val)

template append*(appender: Appender, val: seq[byte]): untyped =
  ## Appends a blob value to the appender.
  block:
    let v = val
    checkAppender(
      duckdb_append_blob(appender,
        if v.len == 0: nil
        else: cast[pointer](addr v[0]), v.len.idx_t),
      appender, "Failed to append blob value of length: " & $v.len)

template append*(appender: Appender): untyped =
  ## Appends a default value to the appender.
  checkAppender(duckdb_append_default(appender),
    appender, "Failed to append default value")

template append*(appender: Appender, val: int8): untyped =
  ## Appends an int8_t value to the appender.
  checkAppender(duckdb_append_int8(appender, val),
    appender, "Failed to append int8 value: " & $val)

template append*(appender: Appender, val: int16): untyped =
  ## Appends an int16_t value to the appender.
  checkAppender(duckdb_append_int16(appender, val),
    appender, "Failed to append int16 value: " & $val)

template append*(appender: Appender, val: int32): untyped =
  ## Appends an int32_t value to the appender.
  checkAppender(duckdb_append_int32(appender, val),
    appender, "Failed to append int32 value: " & $val)

template append*(appender: Appender, val: int64): untyped =
  ## Appends an int64_t value to the appender.
  checkAppender(duckdb_append_int64(appender, val),
    appender, "Failed to append int64 value: " & $val)

template append*(appender: Appender, val: int): untyped =
  ## Appends an int value to the appender (converted to int64).
  checkAppender(duckdb_append_int64(appender, int64(val)),
    appender, "Failed to append int value: " & $val)

template append*(appender: Appender, val: uint8): untyped =
  ## Appends an uint8_t value to the appender.
  checkAppender(duckdb_append_uint8(appender, val),
    appender, "Failed to append uint8 value: " & $val)

template append*(appender: Appender, val: uint16): untyped =
  ## Appends an uint16_t value to the appender.
  checkAppender(duckdb_append_uint16(appender, val),
    appender, "Failed to append uint16 value: " & $val)

template append*(appender: Appender, val: uint32): untyped =
  ## Appends an uint32_t value to the appender.
  checkAppender(duckdb_append_uint32(appender, val),
    appender, "Failed to append uint32 value: " & $val)

template append*(appender: Appender, val: uint64): untyped =
  ## Appends an uint64_t value to the appender.
  checkAppender(duckdb_append_uint64(appender, val),
    appender, "Failed to append uint64 value: " & $val)

template append*(appender: Appender, val: float32): untyped =
  ## Appends a float value to the appender.
  checkAppender(duckdb_append_float(appender, val),
    appender, "Failed to append float32 value: " & $val)

template append*(appender: Appender, val: float64): untyped =
  ## Appends a double value to the appender.
  checkAppender(duckdb_append_double(appender, val),
    appender, "Failed to append float64 value: " & $val)

template append*(appender: Appender, val: string): untyped =
  ## Appends a varchar value to the appender. Empty strings are real empty
  ## strings (not NULL); embedded NUL bytes are preserved.
  checkAppender(duckdb_append_varchar_length(appender, val.cstring, val.len.idx_t),
    appender, "Failed to append string value: " & val)

template append*(appender: Appender, val: DecimalType): untyped =
  ## Appends a `DecimalType` as its decimal text via VARCHAR; DuckDB casts
  ## the text to the target column and rounds it to a `DECIMAL` column's
  ## scale (for example `12.345` into `DECIMAL(10, 2)` becomes `12.35`).
  ## Into a non-DECIMAL column the text is cast to that column's type.
  let text = $val
  checkAppender(
    duckdb_append_varchar_length(appender, text.cstring, text.len.idx_t),
    appender, "Failed to append decimal value: " & text)

template append*(appender: Appender, val: Uuid): untyped =
  ## Appends a UUID through its canonical text representation. The current
  ## DuckDB C API does not expose a typed appender for UUID values.
  let text = $val
  checkAppender(
    duckdb_append_varchar_length(appender, text.cstring, text.len.idx_t),
    appender, "Failed to append UUID value: " & text)

template append*[T: enum](appender: Appender, val: T): untyped =
  ## Appends an enum label as VARCHAR; DuckDB coerces it to an ENUM column.
  let text = $val
  checkAppender(
    duckdb_append_varchar_length(appender, text.cstring, text.len.idx_t),
    appender, "Failed to append enum value: " & text)

template append*(appender: Appender, val: Int128): untyped =
  ## Appends a HugeInt value to the appender.
  checkAppender(duckdb_append_hugeint(appender, val.toHugeInt),
    appender, "Failed to append Int128 value: " & $val)

template append*(appender: Appender, val: UInt128): untyped =
  ## Appends an unsigned HugeInt value to the appender.
  checkAppender(duckdb_append_uhugeint(appender, val.toUHugeInt),
    appender, "Failed to append UInt128 value: " & $val)

template append*(appender: Appender, val: Timestamp): untyped =
  ## Appends a Timestamp value to the appender. Raises `ValueError` for an
  ## uninitialized `Timestamp`.
  block:
    let v = val
    requireInitialized(DateTime(v),
      "append: cannot append an uninitialized DateTime/Timestamp value")
    checkAppender(duckdb_append_timestamp(appender, v.toTimestamp),
      appender, "Failed to append Timestamp value: " & $v)

template append*(appender: Appender, val: DateTime): untyped =
  ## Appends a DateTime value to the appender as a timestamp. Raises
  ## `ValueError` for an uninitialized `DateTime`.
  block:
    let v = val
    requireInitialized(v,
      "append: cannot append an uninitialized DateTime/Timestamp value")
    checkAppender(duckdb_append_timestamp(appender, Timestamp(v).toTimestamp),
      appender, "Failed to append DateTime value: " & $v)

template append*(appender: Appender, val: Time): untyped =
  ## Appends a Time value to the appender.
  checkAppender(duckdb_append_time(appender, val.toTime),
    appender, "Failed to append Time value: " & $val)

template append*(appender: Appender, val: TimeInterval): untyped =
  ## Appends a TimeInterval value to the appender.
  checkAppender(duckdb_append_interval(appender, val.toInterval),
    appender, "Failed to append TimeInterval value: " & $val)

template append*(appender: Appender, val: NimValue): untyped =
  ## Appends a NimValue to the appender.
  ## Complex values that need target-schema information should use the
  ## schema-aware overload or `appendRows(seq[seq[NimValue]])`.
  block:
    let duckVal = val.toDuckValue
    let state = duckdb_append_value(appender, duckVal)
    duckdb_destroy_value(duckVal.addr)
    checkAppender(state, appender, "Failed to append NimValue")

template append*(appender: Appender, val: NimValue, target: LogicalType): untyped =
  ## Appends a NimValue using the target column's logical schema.
  block:
    let duckVal = val.toDuckValue(target)
    if duckVal == nil:
      raise newException(ValueError,
        "schema-driven NimValue conversion returned an invalid value")
    defer:
      if duckVal != nil:
        duckdb_destroy_value(duckVal.addr)
    checkAppender(duckdb_append_value(appender, duckVal), appender,
      "Failed to append schema-driven NimValue")

template append*(appender: Appender, val: DuckStringRef, target: LogicalType): untyped =
  ## Appends a borrowed string/blob cell using the target column's schema.
  ## The referenced bytes remain valid only while the source chunk is alive.
  block:
    let state =
      if not val.valid:
        duckdb_append_null(appender)
      else:
        case toDuckType(target)
        of DuckType.Varchar, DuckType.Bit:
          duckdb_append_varchar_length(appender, cast[cstring](val.data), val.len.idx_t)
        of DuckType.Blob:
          duckdb_append_blob(appender, val.data, val.len.idx_t)
        else:
          raise newException(ValueError,
            "borrowed string value requires VARCHAR, BIT, or BLOB target")
    checkAppender(state, appender, "Failed to append borrowed string value")

proc appendBorrowed*(
    appender: Appender, source: ColumnView, row: int, target: LogicalType) =
  ## Consumes one borrowed nested source view immediately.
  ##
  ## The source view is materialized into an owned `NimValue` before append.
  ## This keeps the source chunk lifetime separate from the appender lifetime.
  if source.kind notin DuckComplexKind:
    raise newException(ValueError,
      "appendBorrowed requires a LIST, ARRAY, STRUCT, MAP, or UNION source")
  if row < 0 or row >= source.length:
    raise newException(ValueError, "appendBorrowed row is out of bounds")
  if source.kind != toDuckType(target):
    raise newException(ValueError, "borrowed source and target types differ")
  if target.handle == nil:
    raise newException(ValueError, "borrowed target logical type is nil")
  let owned = source.toNimValue(row)
  appender.append(owned, target)

template append*(appender: Appender, val: DataChunk): untyped =
  ## Appends a whole DataChunk in one call: the fastest way to bulk-insert, with
  ## no per-value FFI. Not zero-copy: DuckDB copies the chunk into the
  ## appender's buffer (casting columns whose types differ) and again into the
  ## table on flush.
  checkAppender(duckdb_append_data_chunk(appender, val.rawHandle),
    appender, "Failed to append DataChunk")

template append*[T](appender: var Appender, val: Option[T]) =
  ## Appends an ``Option[T]`` value to the appender.
  ## Some values are appended normally; None values emit NULL.
  if val.isSome:
    appender.append(val.get())
  else:
    checkAppender(duckdb_append_null(appender),
      appender, "Failed to append NULL for Option[" & $T & "]")

# ---------------------------------------------------------------------------
# execute — streaming (default)
# ---------------------------------------------------------------------------

template withCachedStatement(con: Connection, query: Query,
    streaming: static bool, body: untyped) =
  ## Runs `body` with `stmt` prepared for `query`, reusing the connection's
  ## cache. The entry is out of the cache while `body` runs; on error the
  ## statement is destroyed instead of being cached again. A streaming
  ## statement is parked until the next execution so a result still open on
  ## the same SQL does not share it.
  block:
    let sql = string(query)
    var prev = con.takeDetachedStatement()
    let prevSql = prev.sql
    var prevStmt = move prev.stmt
    var stmt {.inject.} = con.takeCachedStatement(sql)
    try:
      if stmt.rawHandle == nil:
        stmt = con.newStatement(query)
      body
    except CatchableError:
      destroyStatement(stmt)
      con.setDetachedStatement(prevSql, prevStmt)
      raise
    if prevStmt.rawHandle != nil:
      con.putCachedStatement(prevSql, prevStmt)
    when streaming:
      if con.statementCacheSize > 0:
        con.setDetachedStatement(sql, stmt)
      else:
        con.putCachedStatement(sql, stmt)
    else:
      con.putCachedStatement(sql, stmt)

proc bindArguments[T: Values](statement: Statement, args: T) =
  ## Binds tuple/object `args` to the placeholders of `statement`.
  ##
  ## Positional statements (`?` or `$1`, whose parameter names are "1", "2",
  ## …) keep positional binding: fields are bound in declaration order.
  ## Named statements (`$name`) bind each parameter to the field with the same
  ## name (exact match first, then case-insensitive). A missing field or an
  ## unused field raises `ValueError`. The plan is resolved once per call.
  check(duckdb_clear_bindings(statement),
    "Failed to clear previous prepared statement bindings")
  var params: seq[Parameter]
  var allPositional = true
  for p in statement.parameters:
    params.add p
    if p.name != $p.idx:
      allPositional = false
  if allPositional:
    var fieldCount = 0
    for _, _ in fieldPairs(args):
      inc fieldCount
    if fieldCount != params.len:
      raise newException(ValueError,
        "expected " & $params.len & " arguments, got " & $fieldCount)
    var i = 0
    for value in args.fields:
      check(
        bindVal(statement, i + 1, value),
        "Failed to bind " & $value & "[" & $typedesc(value) & "]",
      )
      inc i
    return

  var fieldNames: seq[string]
  for name, _ in fieldPairs(args):
    fieldNames.add name

  # paramField[pi] = index of the arg field bound to params[pi].
  var paramField = newSeq[int](params.len)
  var used = newSeq[bool](fieldNames.len)
  for pi, p in params:
    var found = -1
    for fi, name in fieldNames:
      if name == p.name:
        if found >= 0:
          raise newException(ValueError,
            "ambiguous field '" & p.name & "' for SQL parameter $" & p.name)
        found = fi
    if found < 0:
      for fi, name in fieldNames:
        if cmpIgnoreCase(name, p.name) == 0:
          if found >= 0:
            raise newException(ValueError,
              "ambiguous case-insensitive field for SQL parameter $" & p.name)
          found = fi
    if found < 0:
      raise newException(ValueError,
        "missing argument for SQL parameter $" & p.name)
    paramField[pi] = found
    used[found] = true
  for fi, wasUsed in used:
    if not wasUsed:
      raise newException(ValueError,
        "unused argument field '" & fieldNames[fi] & "'")

  var fieldIndex = 0
  for _, value in fieldPairs(args):
    for pi in 0 ..< params.len:
      if paramField[pi] == fieldIndex:
        check(
          bindVal(statement, params[pi].idx, value),
          "Failed to bind " & $value & "[" & $typedesc(value) & "]",
        )
    inc fieldIndex

proc executeStreaming*[T: Values](
    con: Connection, statement: Statement, args: T
): QResult[Streaming] {.discardable.} =
  ## Executes a prepared statement with provided arguments, returning a
  ## streaming result. Positional placeholders (`?`, `$1`) bind `args` fields
  ## by position; named placeholders (`$name`) bind by field name (exact then
  ## case-insensitive; missing or unused fields raise `ValueError`).
  bindArguments(statement, args)
  var raw: duckdb_result
  statsTimed(execute):
    checkResult(duckdb_execute_prepared_streaming(statement, raw.addr),
      raw, "execute prepared streaming")
  if not duckdb_result_is_streaming(raw):
    duckdb_destroy_result(raw.addr)
    raise newException(OperationError,
      "executeStreaming with prepared statement did not produce a streaming " &
      "result; use executeMaterialized for DML or non-streaming statements")
  result = newQResult(QResult[Streaming], raw)

proc executeStreaming*[T: Values](
    con: Connection, query: Query, args: T
): QResult[Streaming] {.discardable.} =
  ## Executes a query with arguments, reusing a cached prepared statement if
  ## `con.statementCacheSize` is set, returning a streaming result. Named placeholders (`$name`) bind
  ## by field name of `args`; positional ones bind by position.
  withCachedStatement(con, query, true):
    result = con.executeStreaming(stmt, args)

proc executeStreaming*(con: Connection, statement: Statement): QResult[Streaming] {.discardable.} =
  ## Executes a prepared statement, returning a streaming result.
  ## Raises if the query does not produce a streaming result.
  var raw: duckdb_result
  statsTimed(execute):
    checkResult(duckdb_execute_prepared_streaming(statement, raw.addr),
      raw, "execute prepared streaming")
  if not duckdb_result_is_streaming(raw):
    duckdb_destroy_result(raw.addr)
    raise newException(OperationError,
      "executeStreaming with prepared statement did not produce a streaming " &
      "result; use executeMaterialized for DML or non-streaming statements")
  result = newQResult(QResult[Streaming], raw)

proc execute*(con: Connection, query: Query): QResult[Materialized] {.discardable.} =
  ## Executes a raw query, materializing results upfront.
  ## Use `executeStreaming(con, newStatement(con, query))` for streaming results.
  var raw: duckdb_result
  statsTimed(execute):
    checkResult(duckdb_query(con.rawHandle, query, raw.addr),
      raw, "execute query")
  result = newQResult(QResult[Materialized], raw)

proc execute*[T: Values](
    con: Connection, query: Query, args: T
): QResult[Materialized] {.discardable.} =
  ## Executes a query with arguments, reusing a cached prepared statement if
  ## `con.statementCacheSize` is set, returning a materialized result. Use `executeStreaming` for
  ## streaming.
  withCachedStatement(con, query, false):
    result = con.executeMaterialized(stmt, args)

proc executeStreaming*(pending: PendingQueryResult): QResult[Streaming] {.discardable.} =
  ## Executes a pending query result, returning a streaming result.
  ## The pending result must have been created with `newPendingStreamingResult`.
  var raw: duckdb_result
  statsTimed(execute):
    checkResult(duckdb_execute_pending(pending, raw.addr),
      raw, "execute pending")
  if not duckdb_result_is_streaming(raw):
    duckdb_destroy_result(raw.addr)
    raise newException(OperationError,
      "executeStreaming(pending) requires a streaming pending result; " &
      "use newPendingStreamingResult or executeMaterialized for DML")
  result = newQResult(QResult[Streaming], raw)

# ---------------------------------------------------------------------------
# execute — materialized (for DML and non-streaming queries)
# ---------------------------------------------------------------------------

proc executeMaterialized*(con: Connection, statement: Statement): QResult[Materialized] {.discardable.} =
  ## Executes a prepared statement, materializing results upfront.
  ## Use this for DML statements (INSERT, UPDATE, DELETE) and queries that
  ## do not produce a streaming result.
  var raw: duckdb_result
  statsTimed(execute):
    checkResult(duckdb_execute_prepared(statement, raw.addr),
      raw, "executeMaterialized")
  result = newQResult(QResult[Materialized], raw)

proc executeMaterialized*[T: Values](
    con: Connection, statement: Statement, args: T
): QResult[Materialized] {.discardable.} =
  ## Executes a prepared statement with provided arguments, materializing
  ## results upfront. Suitable for DML statements and non-streaming queries.
  ## Positional placeholders (`?`, `$1`) bind `args` fields by position;
  ## named placeholders (`$name`) bind by field name (exact then
  ## case-insensitive; missing or unused fields raise `ValueError`).
  bindArguments(statement, args)
  var raw: duckdb_result
  statsTimed(execute):
    checkResult(duckdb_execute_prepared(statement, raw.addr),
      raw, "executeMaterialized")
  result = newQResult(QResult[Materialized], raw)

proc executeMaterialized*[T: Values](
    con: Connection, query: Query, args: T
): QResult[Materialized] {.discardable.} =
  ## Executes a query with arguments, reusing a cached prepared statement if
  ## `con.statementCacheSize` is set, then materializing results upfront. Suitable for DML statements
  ## (``INSERT``, ``UPDATE``, ``DELETE``) and non-streaming queries.
  ## Positional placeholders (`?`, `$1`) bind `args` fields by position;
  ## named placeholders (`$name`) bind by field name of `args` (exact then
  ## case-insensitive; missing or unused fields raise `ValueError`).
  ##
  ## .. code-block:: nim
  ##   conn.executeMaterialized(
  ##     "INSERT INTO t VALUES (?, ?, ?)", (1, "hello", 3.14))
  ##   conn.executeMaterialized(
  ##     "INSERT INTO t VALUES ($id, $name)", (id: 1, name: "hello"))
  withCachedStatement(con, query, false):
    result = con.executeMaterialized(stmt, args)

# # ---------------------------------------------------------------------------
# Pending / step-based execution
# ---------------------------------------------------------------------------

proc step*(pending: PendingQueryResult): PendingState =
  ## Execute one chunk of work on a pending query.
  ## Returns the pending state after the step. Use `isFinished` to check
  ## for completion.
  let raw = duckdb_pending_execute_task(pending)
  result = cast[PendingState](raw)

proc isFinished*(state: PendingState): bool {.inline.} =
  ## True when a pending query has no work left — either finished or errored;
  ## collect the result with `executeStreaming` or read `error`.
  duckdb_pending_execution_is_finished(cast[duckdb_pending_state](state))

proc newPendingResult*(statement: Statement): PendingQueryResult =
  ## Wraps `statement` for step-by-step, non-streaming execution: call `step`
  ## until `isFinished`. There is no API yet to collect its rows —
  ## `executeStreaming(pending)` rejects a non-streaming pending result. To
  ## step through a query and then read its rows, use
  ## `newPendingStreamingResult` instead.
  result = PendingQueryResult(nil)
  check(
    duckdbPendingPrepared(statement, result.addr),
    "Failed to execute the pending prepared statement",
    (`=destroy`(result); wasMoved(result)),
  )

proc newPendingStreamingResult*(statement: Statement): PendingQueryResult =
  ## Creates a pending result that executes in a streaming fashion. This is
  ## the pending counterpart of `executeStreaming`; streaming pending results
  ## are what `executeStreaming(pending)` requires.
  result = PendingQueryResult(nil)
  check(
    duckdbPendingPreparedStreaming(statement, result.addr),
    "Failed to execute the pending prepared streaming statement",
    (`=destroy`(result); wasMoved(result)),
  )

proc error*(pqresult: PendingQueryResult): string =
  ## Returns the DuckDB error message for a failed pending query.
  return $duckdbPendingError(pqresult)

# ---------------------------------------------------------------------------
# Appender lifecycle
# ---------------------------------------------------------------------------

proc flush*(appender: Appender) {.discardable.} =
  ## Flush pending rows from the appender to the table.
  ## Call this after `endRow` to commit buffered rows.
  let error = duckdb_appender_flush(appender)
  if error:
    let errorMessage = $duckdb_appender_error(appender)
    raise newException(OperationError, fmt"Failed to flush the appender: {errorMessage}")

proc close*(appender: Appender) {.discardable.} =
  ## Close the appender, flushing any pending rows first.
  ## After closing, the appender cannot accept more rows.
  ## Call `close` or `flush` explicitly when the commit point must be clear.
  let error = duckdb_appender_close(appender)
  if error:
    let errorMessage = $duckdb_appender_error(appender)
    raise newException(OperationError, fmt"Failed to close the appender: {errorMessage}")

proc endRow*(appender: Appender) {.discardable.} =
  ## Signal the end of a row in the appender.
  ## All columns for the current row must have been appended before calling this.
  let error = duckdb_appender_end_row(appender)
  if error:
    let errorMessage = $duckdb_appender_error(appender)
    raise
      newException(OperationError, fmt"Failed to end row for appender: {errorMessage}")

iterator columns*(appender: Appender): AppenderColumn =
  ## Returns the columns in the table that belongs to the appender.
  let nColumns = duckdb_appender_column_count(appender)
  for idx in 0 ..< nColumns:
    yield AppenderColumn(
      idx: idx.int, tpy: newLogicalType(duckdb_appender_column_type(appender, idx))
    )

proc newAppender*(con: Connection, table: string): Appender =
  ## Opens an `Appender` for bulk-inserting rows into `table`. Appended rows
  ## are buffered until `flush` or `close`; the handle is freed on destruction
  ## but rows are **not** flushed automatically.
  result = Appender(nil)
  # DuckDB hands back a live appender even when creation fails (e.g. missing
  # table), so it must be freed. `=destroy` takes its argument by value, so it
  # frees the handle but leaves `result` dangling; reset it with `wasMoved`
  # (no destroy) or the caller's cleanup destroys it a second time. Same for
  # the pending-result constructors above.
  check(
    duckdb_appender_create(con.rawHandle, nil, table.cstring, result.addr),
    fmt"Failed to create appender for table: {table}",
    (`=destroy`(result); wasMoved(result)),
  )

template withAppender*(con: Connection, table: string, name, body) =
  ## Opens an appender on `table`, binds it to `name`, and runs `body`; the
  ## appender is always closed (flushed) when the block exits.
  ##
  ## `close` flushes buffered rows, so if `body` raises, rows appended before
  ## the exception are still written; the original exception is re-raised (a
  ## close failure is ignored in that case so it cannot mask the body's
  ## error). Wrap the block in `con.transaction:` when a partial batch must
  ## roll back on failure.
  block:
    var name = con.newAppender(table)
    # Failure is recorded in `except` rather than by a flag set after `body`,
    # so the flag code stays reachable when `body` ends in `raise`/`return`
    # and early exits (`return`/`break`) still close with errors reported.
    var failed = false
    try:
      body
    except CatchableError:
      failed = true
      try:
        name.close()
      except CatchableError:
        discard
      raise
    finally:
      if not failed:
        name.close()

proc newDataChunk*(appender: Appender): DataChunk =
  ## Builds an empty `DataChunk` mirroring the appender's target-table columns;
  ## populate it with the `qresult` chunk helpers to bulk-append whole chunks
  ## via `append(chunk)`.
  var cols: seq[Column]
  for c in columns(appender):
    cols.add newColumn("", c.tpy, idx = c.idx)
  result = newDataChunk(cols)

proc newChunkBuilder*(appender: Appender): ChunkBuilder =
  ## Returns a `ChunkBuilder` pre-sized to the appender's schema — the
  ## convenient front-end for `newDataChunk`.
  result = newChunkBuilder(newDataChunk(appender))

func fieldNeedsSchema(T: typedesc): bool =
  ## Compile-time check: true when appending a field of type `T` needs the
  ## schema-aware `NimValue` path (nested containers, structs, or maps), false
  ## when a direct scalar appender overload exists.
  when T is Option:
    type Inner = typeof(default(T).get())
    fieldNeedsSchema(Inner)
  elif T is seq[byte] or T is string:
    false
  elif T is DecimalType:
    false
  elif T is seq or T is Table or T is OrderedTable or T is tuple:
    true
  elif T is object:
    const kind = toDuckType(T)
    kind == DuckType.Invalid
  else:
    false

func rowNeedsSchema[T](_: typedesc[T]): bool =
  ## Compile-time check: true when any field of row type `T` needs the
  ## schema-aware path.
  when T is tuple or T is object:
    var probe: T
    for _, field in fieldPairs(probe):
      when fieldNeedsSchema(typeof(field)):
        return true
  false

proc appenderColumnTypes(appender: Appender): seq[LogicalType] =
  ## The appender's target column logical types, in table order.
  for column in columns(appender):
    result.add column.tpy

proc checkUninitTemporal[T](value: T, table, fieldName: string) {.inline.} =
  ## Raises `ValueError` naming the table and field for an uninitialized
  ## `DateTime` or `Timestamp` field value, including `some` of an `Option`.
  when T is Timestamp:
    requireInitialized(DateTime(value),
      "appendRows(\"" & table & "\"): field '" & fieldName &
      "' has an uninitialized Timestamp; set it, or declare it " &
      "Option[Timestamp] (none → NULL, or the column DEFAULT with {.sqlDefault.})")
  elif T is DateTime:
    requireInitialized(value,
      "appendRows(\"" & table & "\"): field '" & fieldName &
      "' has an uninitialized DateTime; set it, or declare it " &
      "Option[DateTime] (none → NULL, or the column DEFAULT with {.sqlDefault.})")
  elif T is Option:
    if value.isSome:
      checkUninitTemporal(value.get, table, fieldName)

template appendRowFieldValue(appender: Appender, field: untyped,
    targetTypes: untyped, index: untyped) =
  ## Appends one field value. An `Option[T]` field marked `sqlDefault` emits
  ## the column DEFAULT when it is `none` and appends `v` for `some(v)`; other
  ## `Option` values go through `append(Option[T])` (NULL for `none`). The
  ## pragma is resolved at compile time.
  when typeof(field) is Option and hasCustomPragma(field, sqlDefault):
    if field.isSome:
      when fieldNeedsSchema(typeof(field.get())):
        if index >= targetTypes.len:
          raise newException(ValueError, "appendRows column count mismatch")
        appender.append(toNimValue(field.get()), targetTypes[index])
      else:
        appender.append(field.get())
    else:
      appender.append()
  elif fieldNeedsSchema(typeof(field)):
    if index >= targetTypes.len:
      raise newException(ValueError, "appendRows column count mismatch")
    appender.append(toNimValue(field), targetTypes[index])
  else:
    appender.append(field)

proc appendRowFields[T: Values](appender: var Appender, row: T,
    targetTypes: seq[LogicalType], table: string) =
  ## Appends each field of `row` in order: scalars go through the direct typed
  ## appender overloads, nested fields convert with `toNimValue` and the
  ## target column's logical type. Used for positional tuple rows and for
  ## object rows whose field order matches the table columns.
  var index = 0
  for name, value in fieldPairs(row):
    checkUninitTemporal(value, table, name)
    appendRowFieldValue(appender, value, targetTypes, index)
    inc index

template appendRowField(appender: Appender, field: untyped,
    targetTypes: untyped, column: untyped, table: untyped,
    fieldName: static string) =
  ## Appends one object field for table column `column`.
  checkUninitTemporal(field, table, fieldName)
  appendRowFieldValue(appender, field, targetTypes, column)

macro appendObjectFieldByIndex(appender: typed, row: typed,
    fieldIndex: typed, targetTypes: typed, column: typed,
    table: typed): untyped =
  ## Dispatches to field `fieldIndex` of the object `row` with a compile-time
  ## `case` over its fields, so the per-row path does no string lookup.
  let impl = row.getTypeInst.getTypeImpl
  if impl.kind != nnkObjectTy:
    error("appendRows expects an object type", row)
  let appendTpl = bindSym"appendRowField"
  var caseStmt = nnkCaseStmt.newTree(fieldIndex)
  var index = 0
  for defs in impl[2]:
    if defs.kind == nnkIdentDefs:
      for j in 0 ..< defs.len - 2:
        var fieldIdent = defs[j]
        while fieldIdent.kind in {nnkPragmaExpr, nnkPostfix}:
          fieldIdent =
            if fieldIdent.kind == nnkPragmaExpr: fieldIdent[0]
            else: fieldIdent[1]
        let access = newDotExpr(row, fieldIdent)
        let fieldName =
          if fieldIdent.kind in {nnkIdent, nnkSym}: fieldIdent.strVal
          else: $fieldIdent
        caseStmt.add nnkOfBranch.newTree(newLit(index),
          newCall(appendTpl, appender, access, targetTypes, column, table,
            newLit(fieldName)))
        inc index
  caseStmt.add nnkElse.newTree(
    quote do:
      raise newException(ValueError, "appendRows: field index out of range"))
  result = caseStmt

proc findColumnField(fieldNames: openArray[string], columnName,
    table: string): int =
  ## Finds the field matching `columnName`: exact match first, then a
  ## case-insensitive fallback; raises `ValueError` when several fields match
  ## equally well (same rule as `struct_mapping.findField`).
  result = -1
  for index, name in fieldNames:
    if name == columnName:
      if result >= 0:
        raise newException(ValueError,
          "ambiguous field for column '" & columnName &
          "' in appendRows to table '" & table & "'")
      result = index
  if result >= 0:
    return

  for index, name in fieldNames:
    if cmpIgnoreCase(name, columnName) == 0:
      if result >= 0:
        raise newException(ValueError,
          "ambiguous case-insensitive field for column '" & columnName &
          "' in appendRows to table '" & table & "'")
      result = index

func needsUninitCheck(T: typedesc): bool =
  when T is Option:
    needsUninitCheck(typeof(default(T).get()))
  else:
    T is Timestamp or T is DateTime

func hasSqlDefaultField[T: object](_: typedesc[T]): bool =
  var probe: T
  for _, field in fieldPairs(probe):
    when hasCustomPragma(field, sqlDefault):
      return true

template optionBase(T: typedesc): typedesc =
  when T is Option: typeof(default(T).get()) else: T

proc bulkFieldMatches[T: object](td: TableDescription, column,
    fieldIndex: int): bool =
  var probe: T
  var index = 0
  for _, field in fieldPairs(probe):
    if fieldIndex == index:
      let colType = td.columnType(column)
      if toDuckType(colType) != seqFieldDuckType(typeof(field)):
        return false
      when seqFieldDuckType(typeof(field)) == DuckType.Decimal:
        when hasCustomPragma(field, duckDecimal):
          const pragma = decimalPragmaArgs(field)
          if duckdb_decimal_width(colType.handle) != uint8(pragma[0]) or
              duckdb_decimal_scale(colType.handle) != uint8(pragma[1]):
            return false
        else:
          if duckdb_decimal_width(colType.handle) != 18'u8 or
              duckdb_decimal_scale(colType.handle) != 3'u8:
            return false
      elif seqFieldDuckType(typeof(field)) == DuckType.Enum:
        let expected = field_writers.enumLabels[optionBase(typeof(field))]()
        let actual = colType.enumLabels[]
        if expected.len != actual.len:
          return false
        for i in 0 ..< expected.len:
          if expected[i] != actual[i]:
            return false
      return true
    inc index

proc canBulkAppend[T: object](td: TableDescription,
    columnFields: seq[int]): bool =
  ## True when every table column is matched by an object field of the exact
  ## same DuckDB logical type, with no `sqlDefault` or missing column.
  if columnFields.len == 0 or hasSqlDefaultField(T):
    return false
  for column, fieldIndex in columnFields:
    if fieldIndex < 0 or not bulkFieldMatches[T](td, column, fieldIndex):
      return false
  result = true

macro isPlainObject(T: typedesc): bool =
  ## True for objects without inheritance and without `case`/`when` fields, whose
  ## fields sit at the same offset in every value.
  let impl = getTypeImpl(getTypeInst(T)[1])
  proc plain(node: NimNode): bool =
    if node.kind in {nnkRecCase, nnkRecWhen}:
      return false
    for child in node:
      if not plain(child):
        return false
    true
  newLit(impl.kind == nnkObjectTy and impl[1].kind == nnkEmpty and plain(impl[2]))

func allFieldsWritable[T: object](_: typedesc[T]): bool =
  var probe: T
  for _, field in fieldPairs(probe):
    const kind = fieldDuckType(typeof(field))
    when kind == DuckType.Invalid:
      return false
    else:
      var column: Vector[kind]
      when not compiles(writeFieldValue(column, 0, field)):
        return false
  true

template bulkRowType(T: typedesc): bool =
  ## Whether rows of `T` can be written one column at a time. Other rows take
  ## the row-by-row path.
  when T is object:
    when not rowNeedsSchema(T) and isPlainObject(T):
      const writable = allFieldsWritable(T)
      writable
    else:
      false
  else:
    false

proc fillBulkColumn[F](chunk: var DataChunk, column: int, first: ptr F,
    stride, n: int, table, name: string) =
  ## Writes `n` values into one column of `chunk`. `first` is the field in the
  ## first row and `stride` the size of a row.
  const kind = fieldDuckType(F)
  var output = initVector[kind](
    duckdb_data_chunk_get_vector(chunk.rawHandle, column.idx_t), n)
  for row in 0 ..< n:
    let value = cast[ptr F](cast[uint](first) + uint(row * stride))
    when needsUninitCheck(F):
      checkUninitTemporal(value[], table, name)
    writeFieldValue(output, row, value[])

proc fillBulkChunk[T: object](chunk: var DataChunk, columnFields: seq[int],
    rows: openArray[T], start, n: int, table: string) =
  ## Writes `n` rows of `rows` from `start` into `chunk`, one column at a time.
  var fieldIndex = 0
  for name, field in fieldPairs(rows[start]):
    for column, source in columnFields:
      if source == fieldIndex:
        fillBulkColumn(chunk, column, unsafeAddr field, sizeof(T), n, table, name)
    inc fieldIndex

type
  AppendPlan = object
    ## Per-call mapping from table columns to object fields (or positional
    ## tuple fields), plus cached target column types when needed.
    identity: bool           ## True when fields already align with columns.
    columnFields: seq[int]   ## Object rows: column -> field index, -1 = DEFAULT.
    targetTypes: seq[LogicalType]
    bulk: bool               ## Use the DataChunk fast path for object rows.

  BulkWriter = object
    ## Reusable DataChunk for the bulk append fast path.
    chunk: DataChunk
    started: bool

proc initBulkWriter(plan: AppendPlan): BulkWriter =
  var columns = newSeq[Column](plan.targetTypes.len)
  for ci, ltype in plan.targetTypes:
    columns[ci] = newColumn("", ltype, ci)
  result.chunk = newDataChunk(columns)

proc appendBulk[T: Values](writer: var BulkWriter, appender: var Appender,
    plan: AppendPlan, rows: openArray[T], start, n: int, table: string) =
  when bulkRowType(T):
    if writer.started:
      duckdb_data_chunk_reset(writer.chunk.rawHandle)
    else:
      writer.started = true
    writer.chunk.setSize(n)
    fillBulkChunk(writer.chunk, plan.columnFields, rows, start, n, table)
    appender.append(writer.chunk)

proc appendBulkOpenArray[T: Values](appender: var Appender, plan: AppendPlan,
    rows: openArray[T], table: string) =
  when bulkRowType(T):
    if rows.len > 0:
      var writer = initBulkWriter(plan)
      var base = 0
      while base < rows.len:
        let n = min(VECTOR_SIZE, rows.len - base)
        writer.appendBulk(appender, plan, rows, base, n, table)
        base += n

proc appendBulkIterator[T: Values](appender: var Appender, plan: AppendPlan,
    table: string, rows: iterator(): T) =
  when bulkRowType(T):
    var writer = initBulkWriter(plan)
    var buffer = newSeq[T](VECTOR_SIZE)
    var count = 0
    for row in rows():
      buffer[count] = row
      inc count
      if count == VECTOR_SIZE:
        writer.appendBulk(appender, plan, buffer, 0, count, table)
        count = 0
    if count > 0:
      writer.appendBulk(appender, plan, buffer, 0, count, table)

proc appendBulkProducer[T: Values](appender: var Appender, plan: AppendPlan,
    table: string, produce: proc(emit: proc(row: T) {.closure.}) {.closure.}) =
  when bulkRowType(T):
    var writer = initBulkWriter(plan)
    var buffer = newSeq[T](VECTOR_SIZE)
    var count = 0
    let appenderPtr = addr appender
    let emit = proc(row: T) {.closure.} =
      buffer[count] = row
      inc count
      if count == VECTOR_SIZE:
        writer.appendBulk(appenderPtr[], plan, buffer, 0, count, table)
        count = 0
    produce(emit)
    if count > 0:
      writer.appendBulk(appenderPtr[], plan, buffer, 0, count, table)

proc prepareAppendPlan[T: Values](con: Connection, table: string,
    appender: Appender): AppendPlan =
  ## Validates and plans the field-to-column mapping once per call, before any
  ## row is consumed. Object rows match columns by name (a field's `sqlName`
  ## pragma replaces its Nim field name); tuple rows stay positional. Raises
  ## `ValueError` on an extra field or an ambiguous match.
  when rowNeedsSchema(T):
    result.targetTypes = appenderColumnTypes(appender)
  when T is object:
    let fields = fieldColumnNames(T)
    let td = newTableDescription(con, table)
    let nCols = td.columnCount
    result.columnFields = newSeq[int](nCols)
    var used = newSeq[bool](fields.len)
    result.identity = nCols == fields.len
    for col in 0 ..< nCols:
      let fieldIndex = findColumnField(fields, td.columnName(col), table)
      result.columnFields[col] = fieldIndex
      if fieldIndex >= 0:
        used[fieldIndex] = true
      if fieldIndex != col:
        result.identity = false
    for fieldIndex, wasUsed in used:
      if not wasUsed:
        raise newException(ValueError,
          "appendRows: field '" & fields[fieldIndex] &
          "' has no matching column in table '" & table & "'")
    when bulkRowType(T):
      result.bulk = canBulkAppend[T](td, result.columnFields)
      if result.bulk:
        result.targetTypes = newSeq[LogicalType](nCols)
        for col in 0 ..< nCols:
          result.targetTypes[col] = td.columnType(col)
  else:
    result.identity = true

proc appendRowByPlan[T: Values](appender: var Appender, row: T,
    plan: AppendPlan, table: string) =
  ## Appends one row according to the prepared plan. The identity fast path
  ## runs the original positional per-row code.
  when T is object:
    if plan.identity:
      appendRowFields(appender, row, plan.targetTypes, table)
    else:
      for column in 0 ..< plan.columnFields.len:
        let fieldIndex = plan.columnFields[column]
        if fieldIndex < 0:
          appender.append()   # column DEFAULT (NULL when none is declared)
        else:
          appendObjectFieldByIndex(appender, row, fieldIndex,
            plan.targetTypes, column, table)
  else:
    appendRowFields(appender, row, plan.targetTypes, table)

proc transactionActive*(con: Connection): bool =
  ## True when `con` already has an open transaction. Two reads of
  ## `current_transaction_id()` share an id inside an explicit transaction and
  ## differ per statement in autocommit mode; a nested BEGIN would instead
  ## abort the open transaction.
  try:
    let first = con.execute("SELECT current_transaction_id()").scalar(DuckType.UBigInt)
    let second = con.execute("SELECT current_transaction_id()").scalar(DuckType.UBigInt)
    result = first == second
  except Exception:
    # An aborted transaction rejects even this read; leave rollback to caller.
    result = true

template atomicAppend(con: Connection, appender: var Appender,
    singleFlush: bool, body: untyped) =
  ## Runs `body` atomically: starts a transaction when `con` has none open and
  ## commits on success, rolling back (after clearing `appender`) on failure.
  ## Inside an existing transaction it runs `body` and leaves commit/rollback
  ## to the caller.
  ##
  ## `singleFlush` says that all rows fit in the appender's buffer. DuckDB then
  ## writes them in one atomic step when the appender closes, so no transaction
  ## is needed, which makes small appends much cheaper.
  if singleFlush or transactionActive(con):
    try:
      body
    except Exception:
      if cast[ptr duckdbAppender](appender) != nil:
        discard duckdb_appender_clear(appender)
      raise
  else:
    con.execute("BEGIN TRANSACTION")
    var committed = false
    try:
      body
      con.execute("COMMIT TRANSACTION")
      committed = true
    except Exception:
      if not committed:
        if cast[ptr duckdbAppender](appender) != nil:
          discard duckdb_appender_clear(appender)
        try:
          con.execute("ROLLBACK TRANSACTION")
        except Exception:
          discard
      raise

proc appendRows*[T: Values](con: Connection, table: string, ent: openArray[T]) =
  ## Appends tuple or object rows from an `openArray`.
  ##
  ## Each row is consumed immediately through the typed appender overloads;
  ## the appender does not retain the caller's row storage. `Option` fields map
  ## to values or NULL through `append(Option[T])`; a field marked with the
  ## `sqlDefault` pragma whose type is `Option[T]` emits the column DEFAULT
  ## when it is `none` and writes its value when it is `some(v)`. Without the
  ## pragma, `none` still writes NULL. A non-`Option` field with `sqlDefault`
  ## always writes its value. `DecimalType` fields use the direct decimal
  ## appender overload. Nested fields (`seq[T]`, objects, tuples,
  ## `Table`/`OrderedTable`, and `Option` of them) are converted with
  ## `toNimValue` and appended using the target column's logical type.
  ## Uninitialized `DateTime`/`Timestamp` values raise `ValueError` naming the
  ## field and table.
  ##
  ## Object rows match table columns by name (exact first, then
  ## case-insensitive), honoring the `sqlName` field pragma when present. A
  ## table column without a matching field receives its DEFAULT (NULL when none
  ## is declared); an object field without a matching column raises
  ## `ValueError` before any row is appended. Tuple rows (named or anonymous)
  ## are matched positionally.
  var appender = Appender(nil)
  con.atomicAppend(appender, singleFlush = ent.len < VECTOR_SIZE):
    appender = newAppender(con, table)
    let plan = prepareAppendPlan[T](con, table, appender)
    if plan.bulk:
      appendBulkOpenArray(appender, plan, ent, table)
    else:
      for row in ent:
        appendRowByPlan(appender, row, plan, table)
        appender.endRow()
    appender.flush()

proc appendRows*[T: Values](
    con: Connection, table: string, rows: iterator(): T) =
  ## Appends tuple or object rows produced by an iterator.
  ##
  ## Rows are consumed one at a time and are not retained after the appender
  ## accepts them. Use `Option` fields for nullable columns. Nested fields are
  ## supported the same way as in the `openArray` overload, including a
  ## `sqlDefault` `Option` field emitting the column DEFAULT for `none`.
  ## Uninitialized `DateTime`/`Timestamp` values raise `ValueError` naming the
  ## field and table.
  ##
  ## Object rows match columns by name (exact first, then case-insensitive),
  ## honoring the `sqlName` field pragma; missing columns get their DEFAULT,
  ## extra fields raise `ValueError` (the plan is validated before the first
  ## row is consumed), and tuples are positional.
  var appender = Appender(nil)
  con.atomicAppend(appender, singleFlush = false):
    appender = newAppender(con, table)
    let plan = prepareAppendPlan[T](con, table, appender)
    if plan.bulk:
      appendBulkIterator(appender, plan, table, rows)
    else:
      for row in rows():
        appendRowByPlan(appender, row, plan, table)
        appender.endRow()
    appender.flush()

proc appendRows*[T: Values](
    con: Connection, table: string,
    produce: proc(emit: proc(row: T) {.closure.}) {.closure.}) =
  ## Appends tuple or object rows generated by a callback.
  ##
  ## The callback receives an emitter and may produce rows lazily. The emitter
  ## consumes each row immediately; neither the callback nor the appender
  ## retains caller-owned row storage after emission. Nested fields are
  ## supported the same way as in the `openArray` overload, including a
  ## `sqlDefault` `Option` field emitting the column DEFAULT for `none`.
  ## Uninitialized `DateTime`/`Timestamp` values raise `ValueError` naming the
  ## field and table.
  ##
  ## Object rows match columns by name (exact first, then case-insensitive),
  ## honoring the `sqlName` field pragma; missing columns get their DEFAULT,
  ## extra fields raise `ValueError` (the plan is validated before the callback
  ## runs), and tuples are positional.
  var appender = Appender(nil)
  con.atomicAppend(appender, singleFlush = false):
    appender = newAppender(con, table)
    let plan = prepareAppendPlan[T](con, table, appender)
    if plan.bulk:
      appendBulkProducer(appender, plan, table, produce)
    else:
      let emit = proc(row: T) {.closure.} =
        appendRowByPlan(appender, row, plan, table)
        appender.endRow()
      produce(emit)
    appender.flush()

proc appendRows*[T](con: Connection, table: string, ent: seq[seq[T]]) =
  ## Appends homogeneous rows in vector-sized chunks.
  ##
  ## Numeric values are written directly into a DataChunk and cross the
  ## appender boundary once per chunk instead of once per cell. Variable-width
  ## values still require DuckDB to copy their bytes into owned storage.
  var appender = Appender(nil)
  con.atomicAppend(appender, singleFlush = ent.len < VECTOR_SIZE):
    appender = newAppender(con, table)
    let targetColumns = duckdb_appender_column_count(appender).int
    if ent.len == 0:
      appender.flush()
    else:
      let ncols = ent[0].len
      if ncols != targetColumns:
        raise newException(ValueError, "appendRows column count mismatch")
      var columns = newSeq[Column](ncols)
      for ci in 0 ..< ncols:
        columns[ci] = newColumn("", newLogicalType(colDuckTypeOf(T)), ci)
      var first = 0
      while first < ent.len:
        let n = min(VECTOR_SIZE, ent.len - first)
        let chunk = newDataChunk(columns)
        chunk.setSize(n)
        var vectors = newSeq[Vector[colDuckTypeOf(T)]](ncols)
        for ci in 0 ..< ncols:
          vectors[ci] = chunk.bindAs(ci, colDuckTypeOf(T))
        for ri in 0 ..< n:
          let row = ent[first + ri]
          if row.len != ncols:
            raise newException(ValueError, "appendRows column count mismatch")
          for ci in 0 ..< ncols:
            vectors[ci][ri] = row[ci]
        appender.append(chunk)
        first += n
      appender.flush()

proc appendRows*[T](con: Connection, table: string, ent: seq[seq[Option[T]]]) =
  ## Appends a sequence of sequences of ``Options[T]`` to a specified table in a DuckDB database.
  var appender = Appender(nil)
  con.atomicAppend(appender, singleFlush = ent.len < VECTOR_SIZE):
    appender = newAppender(con, table)
    for row in ent:
      for val in row:
        appender.append(val)
      appender.endRow()
    appender.flush()

proc appendNimValueRows(
    con: Connection, table: string,
    produce: proc(emit: proc(row: seq[NimValue]) {.closure.}) {.closure.}
) =
  ## Shared schema-driven implementation for dynamic row producers.
  var appender = Appender(nil)
  con.atomicAppend(appender, singleFlush = false):
    appender = newAppender(con, table)
    var targetTypes: seq[LogicalType]
    for column in appender.columns:
      targetTypes.add(column.tpy)

    let emit = proc(row: seq[NimValue]) {.closure.} =
      if row.len != targetTypes.len:
        raise newException(ValueError, "appendRows column count mismatch")
      for i, value in row:
        appender.append(value, targetTypes[i])
      appender.endRow()
    produce(emit)
    appender.flush()

proc appendRows*(con: Connection, table: string, ent: seq[seq[NimValue]]) =
  ## Appends dynamic NimValue rows using the target table schema.
  ##
  ## The target logical types are cached once from the appender. This permits
  ## empty, NULL-first, nested, map, union, and enum values that cannot infer
  ## their type from the value alone. The operation is transaction-backed so a
  ## conversion or appender failure does not leave a partial dynamic insert.
  appendNimValueRows(con, table,
    proc(emit: proc(row: seq[NimValue]) {.closure.}) {.closure.} =
      for row in ent:
        emit(row))

proc appendRows*(
    con: Connection, table: string,
    produce: proc(emit: proc(row: seq[NimValue]) {.closure.}) {.closure.}
) =
  ## Produces dynamic NimValue rows lazily through the target-schema appender.
  appendNimValueRows(con, table, produce)

proc newAppender*[T](con: Connection, table: string, ent: seq[seq[T]]) {.
    deprecated: "use appendRows".} =
  ## Appends rows to a table; use `appendRows` instead.
  appendRows(con, table, ent)

proc newAppender*[T](con: Connection, table: string, ent: seq[seq[Option[T]]]) {.
    deprecated: "use appendRows".} =
  ## Appends rows to a table; use `appendRows` instead.
  appendRows(con, table, ent)
