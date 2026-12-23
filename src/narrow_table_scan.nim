## Register Arrow data (narrow `RecordBatch` / `ArrowTable`) as DuckDB views.
##
## There are two ways to register Arrow data:
##   * `newMaterialized` converts everything once, at registration. Repeated
##     scans are then as cheap as possible.
##   * `newArrowSource` keeps the Arrow data and converts one window of rows at a
##     time while a query runs, only for the columns the query uses. Registering
##     is quicker and takes almost no extra memory; a full scan is somewhat
##     slower.
##
## The path of `newMaterialized` is:
##
##   RecordBatch
##     --(1) narrow `slice` (offset/length window, buffers shared)-->
##     --(2) exportRecordBatchArray -> ArrowArray C struct-->
##     --(3) duckdb_data_chunk_from_arrow, at registration (DuckDB takes
##           ownership of the Arrow buffers; see below for what it copies) -->
##     --(4) duckdb_vector_reference_vector per column at scan time
##           (the output vector references the converted vector; no data
##           is moved) -->
##   table-function output chunk
##
## What step (3) copies depends on the column type (DuckDB's
## `ArrowToDuckDBConversion`, checked against v2.0.1):
##   * fixed-width numerics, date32 and timestamps: no copy; the DuckDB vector
##     points at the Arrow buffer (DuckDB copies only if it is misaligned).
##   * utf8/binary: a 16-byte `string_t` per row is built; strings of at most
##     12 bytes are copied inline, longer ones point into the Arrow buffer.
##   * booleans (bit-packed to one byte per row), list/map offsets (to
##     `list_entry_t`), time, interval and some decimal/timezone kinds: copied
##     or converted value by value.
##   * validity bitmaps: copied whenever the column has nulls.
## Step (4) aliases the output vector to the converted vector via
## `duckdb_vector_reference_vector`, so nothing is copied per scan.
##
## Ownership notes:
##   * Per DuckDB's contract (`duckdb_data_chunk_from_arrow`), the resulting
##     DataChunk **retains ownership of the underlying Arrow data** — the
##     ArrowArray's buffers are not copied and are not released by us.  The
##     exported ArrowArray C struct must therefore NOT be released after
##     conversion: doing so would free buffers the DuckDB chunk still owns
##     (use-after-free / double-free).  DuckDB takes over the ArrowArray's
##     release responsibility.
##   * The exported ArrowSchema, by contrast, is consumed by
##     `duckdb_schema_from_arrow` to build the converted schema and is not the
##     buffer owner, so it is released (and its GLib wrapper freed) on every
##     path, including when `convertSchema` raises.
##   * The ArrowArray struct wrapper is freed after DuckDB copies the C Data
##     Interface struct. The underlying Arrow buffers remain owned by DuckDB's
##     converted chunk and are released through DuckDB's retained callback.
##     If conversion fails, DuckDB never took ownership and the array is
##     released here instead.

when not defined(features.nimdrake.arrow):
  {.error: "narrow_table_scan.nim requires -d:features.nimdrake.arrow".}

import std/algorithm
import narrow
import /[database, ffi, types, qresult, arrow]
import narrow/interop/cdata

# ---------------------------------------------------------------------------
# Conversion primitives
#
# DuckDB's C API receives `struct ArrowSchema*` / `struct ArrowArray*` which
# DuckDB only forward-declares; the real layout is defined by the Arrow C Data
# Interface ABI.  In Nim the forward-declared types are `struct_ArrowSchema`
# and `struct_ArrowArray` (opaque objects in generated.nim).  We use the
# hand-rolled `ArrowSchema`/`ArrowArray` from arrow.nim (which match the ABI)
# for accessing `release` fields, and cast to the opaque types when calling
# the DuckDB FFI.
# ---------------------------------------------------------------------------

proc convertSchema(
    conn: duckdb_connection, cAbiSchema: pointer
): duckdb_arrow_converted_schema =
  let err = duckdb_schema_from_arrow(
    conn, cast[ptr struct_ArrowSchema](cAbiSchema), result.addr)
  if duckdbErrorDataHasError(err).bool:
    let msg = $duckdb_error_data_message(err)
    duckdb_destroy_error_data(err.addr)
    raise newException(OperationError, "duckdb_schema_from_arrow: " & msg)

proc convertChunk(
    conn: duckdb_connection, cAbiArray: pointer,
    convSchema: duckdb_arrow_converted_schema
): duckdb_data_chunk =
  let err = duckdb_data_chunk_from_arrow(
    conn, cast[ptr struct_ArrowArray](cAbiArray), convSchema, result.addr)
  if duckdbErrorDataHasError(err).bool:
    let msg = $duckdb_error_data_message(err)
    duckdb_destroy_error_data(err.addr)
    raise newException(OperationError, "duckdb_data_chunk_from_arrow: " & msg)

proc logicalTypeOf(vec: duckdb_vector): LogicalType =
  newLogicalType(duckdb_vector_get_column_type(vec))

proc buildChunkMeta(schema: Schema, chunk: duckdb_data_chunk): ChunkMeta =
  ## Derive a `ChunkMeta` (columns + name index) from the converted chunk's
  ## DuckDB vectors, using the narrow `Schema` for column names.  Called once
  ## per source; the meta is then shared by every window chunk.
  let n = schema.nFields
  var cols = newSeq[Column](n)
  for i in 0 ..< n:
    let vec = duckdb_data_chunk_get_vector(chunk, i.idx_t)
    cols[i] = newColumn(schema[i].name, logicalTypeOf(vec), i)
  result = newChunkMeta(cols)

# ---------------------------------------------------------------------------
# Batch conversion — windowed at STANDARD_VECTOR_SIZE rows
# ---------------------------------------------------------------------------
#
# Table-function output chunks hold at most `duckdb_vector_size()` rows, but an
# Arrow record batch can be arbitrarily large.  Each batch is therefore cut
# into windows with narrow's zero-copy `slice` (offset/length only — buffers
# are shared) and every window is converted into its own chunk.  The scan then
# serves one window per call without any slicing or copying at fill time.

proc releaseSchema(cAbiSchema: pointer) =
  ## Releases an exported ArrowSchema and frees its GLib wrapper. Call exactly
  ## once per export. Safe after `duckdb_schema_from_arrow`: the exported
  ## schema is not the Arrow buffer owner.
  ##
  ## The release callback must run on the exported struct itself (not a copy)
  ## so the C Data Interface contract holds: the callback marks *that* struct
  ## released by nulling its `release` field.
  if cAbiSchema == nil:
    return
  let s = cast[ptr ArrowSchema](cAbiSchema)
  if not s.release.isNil:
    s.release(s)
  g_free(cAbiSchema)

proc exportArrayForScan(batch: RecordBatch): pointer =
  ## Prefer Narrow's array-only export. Older Narrow 0.0.1 releases only
  ## provide the paired export, so release that unused schema immediately.
  when compiles(exportRecordBatchArray(batch)):
    exportRecordBatchArray(batch)
  else:
    let exported = exportRecordBatch(batch)
    releaseSchema(exported[1])
    exported[0]

proc convertWindow(
    conn: duckdb_connection, batch: RecordBatch,
    convSchema: duckdb_arrow_converted_schema
): duckdb_data_chunk =
  ## Exports one (window of a) RecordBatch and converts it. The converted schema
  ## is supplied by the caller and reused across all windows.
  let cAbiArray = exportArrayForScan(batch)
  try:
    result = convertChunk(conn, cAbiArray, convSchema)
  except:
    # DuckDB nulls the input release callback once it copies ownership into the
    # output chunk. If conversion fails before that transfer, release the
    # original Arrow buffers before freeing the outer GLib wrapper.
    let array = cast[ptr ArrowArray](cAbiArray)
    if array != nil and array.release != nil:
      array.release(array)
    raise
  finally:
    # DuckDB copies the ArrowArray struct during conversion; only the wrapper
    # remains ours after the call. The buffers are owned by DuckDB thereafter.
    g_free(cAbiArray)

proc convertBatchInto(
    q: var QResult[Materialized], conn: duckdb_connection,
    batch: RecordBatch, convSchema: duckdb_arrow_converted_schema
) =
  ## Convert one RecordBatch (windowed at STANDARD_VECTOR_SIZE) and append the
  ## resulting DuckDB-owned DataChunks to `q`.  `convSchema` is the Arrow schema
  ## already converted by the caller (once per ArrowTable) and shared by all of
  ## its batches.  Column metadata is derived from the first window of the
  ## first batch and stored on `q.meta`; it is then shared by every chunk.
  let vecSize = duckdb_vector_size().int64
  let nRows = batch.nRows.int64

  var haveCols = q.meta != nil and q.meta.columns.len > 0

  if nRows == 0:
    # Preserve column definitions (and EOF behaviour) for empty input.
    let rawChunk = convertWindow(conn, batch, convSchema)
    if not haveCols:
      q.meta = buildChunkMeta(batch.schema, rawChunk)
    q.chunks.add newDataChunk(rawChunk, q.meta)
    return

  var off = 0'i64
  while off < nRows:
    let n = min(vecSize, nRows - off)
    let win =
      if off == 0 and n == nRows: batch
      else: batch.slice(off, n)
    let rawChunk = convertWindow(conn, win, convSchema)
    if not haveCols:
      q.meta = buildChunkMeta(batch.schema, rawChunk)
      haveCols = true
    q.chunks.add newDataChunk(rawChunk, q.meta)
    off += n

# ---------------------------------------------------------------------------
# Lazy source — convert one window per scan call
# ---------------------------------------------------------------------------

type
  OwnedConvSchema = object
    handle: duckdb_arrow_converted_schema
    owned: bool

  OwnedConn = object
    ## A connection of the source's own: a registered table can be scanned after
    ## the connection that registered it was closed.
    handle: duckdb_connection

  ArrowScan* = ref object ## Lazy `TableSource` over one or more narrow batches.
    batches: seq[RecordBatch]
    schema: Schema
    conn: OwnedConn
    conv: OwnedConvSchema
    cols: seq[Column]
    totalRows: int64

  ArrowScanState = ref object
    conv: OwnedConvSchema
    batchIdx: int
    rowOff: int64
    kept: seq[int]
    outputMap: seq[int]

proc `=destroy`(c: OwnedConvSchema) =
  if c.owned and c.handle != nil:
    duckdb_destroy_arrow_converted_schema(c.handle.addr)

proc `=destroy`(c: OwnedConn) =
  if c.handle != nil:
    duckdb_disconnect(c.handle.addr)

proc `=copy`(dest: var OwnedConn, source: OwnedConn) {.error.}

proc openOwnConn(conn: Connection): OwnedConn =
  if duckdb_connect(conn.rawDbHandle, result.handle.addr) != enumDuckDbState.Duckdbsuccess:
    raise newException(OperationError,
      "Failed to open a connection for the Arrow scan")

proc makeArrowScan(
    schema: Schema, batches: seq[RecordBatch], conn: Connection
): ArrowScan =
  let cSchema = exportSchema(schema)
  defer: releaseSchema(cSchema)
  let convSchema = convertSchema(conn.rawHandle, cSchema)
  var totalRows = 0'i64
  for b in batches: totalRows += b.nRows
  var src = ArrowScan(
    batches: batches, schema: schema, conn: openOwnConn(conn),
    conv: OwnedConvSchema(handle: convSchema, owned: true),
    totalRows: totalRows)
  try:
    let emptyBatch =
      if batches.len > 0: batches[0].slice(0, 0)
      else: newRecordBatchBuilder(schema).flush()
    let rawChunk = convertWindow(conn.rawHandle, emptyBatch, convSchema)
    try:
      src.cols = buildChunkMeta(schema, rawChunk).columns
    finally:
      duckdb_destroy_data_chunk(rawChunk.addr)
  except:
    var c {.cursor.} = src.conv
    if c.owned and c.handle != nil:
      duckdb_destroy_arrow_converted_schema(c.handle.addr)
    src.conv.handle = nil
    raise
  result = src

proc newProjectedFiller*(
    src: ArrowScan, projectedIds: seq[int]
): FillFn {.gcsafe.} =
  ## Converts one window per call, only for the columns the scan projects.
  let nCols = src.schema.nFields
  var kept = newSeq[int]()
  for sourceIndex in projectedIds:
    doAssert sourceIndex >= 0 and sourceIndex < nCols,
      "projected source column out of range"
    if sourceIndex notin kept:
      kept.add sourceIndex
  kept.sort()

  var state = ArrowScanState(kept: kept)
  var outputMap = newSeq[int](projectedIds.len)
  for i, sourceIndex in projectedIds:
    outputMap[i] = kept.find(sourceIndex)
  state.outputMap = outputMap

  if kept.len == nCols:
    state.conv = OwnedConvSchema(handle: src.conv.handle, owned: false)
  else:
    {.cast(gcsafe).}:
      var fields = newSeq[Field](kept.len)
      for i, sourceIndex in kept:
        fields[i] = src.schema[sourceIndex]
      let projSchema = newSchema(fields)
      let cSchema = exportSchema(projSchema)
      defer: releaseSchema(cSchema)
      state.conv = OwnedConvSchema(
        handle: convertSchema(src.conn.handle, cSchema), owned: true)

  let vecSize = duckdb_vector_size().int64
  let batches = src.batches
  let conv = state.conv.handle
  result = proc(chunk: duckdb_data_chunk): int {.closure, gcsafe.} =
    let st = state
    while st.batchIdx < batches.len and batches[st.batchIdx].nRows == 0:
      inc st.batchIdx
    if st.batchIdx >= batches.len:
      return 0
    let batch = batches[st.batchIdx]
    let n = min(vecSize, batch.nRows - st.rowOff)
    var win =
      if st.rowOff == 0 and n == batch.nRows: batch
      else: batch.slice(st.rowOff, n)
    st.rowOff += n
    if st.rowOff >= batch.nRows:
      inc st.batchIdx
      st.rowOff = 0
    if st.kept.len == 0:
      return n.int
    if st.kept.len != nCols:
      for ci in countdown(nCols - 1, 0):
        if ci notin st.kept:
          win = win.removeColumn(ci.uint)
    var rawChunk: duckdb_data_chunk
    {.cast(gcsafe).}:
      rawChunk = convertWindow(src.conn.handle, win, conv)
    try:
      for outIdx, keptPos in st.outputMap:
        duckdb_vector_reference_vector(
          duckdb_data_chunk_get_vector(chunk, outIdx.idx_t),
          duckdb_data_chunk_get_vector(rawChunk, keptPos.idx_t))
    finally:
      duckdb_destroy_data_chunk(rawChunk.addr)
    n.int

proc newFiller*(src: ArrowScan): FillFn {.gcsafe.} =
  ## A fresh chunk-filling closure that writes every column.
  var ids = newSeq[int](src.schema.nFields)
  for i in 0 ..< ids.len: ids[i] = i
  src.newProjectedFiller(ids)

proc columns*(src: ArrowScan): seq[Column] =
  ## The DuckDB columns of the scanned Arrow data.
  src.cols

proc cardinality*(src: ArrowScan): Cardinality =
  knownCardinality(src.totalRows.int, true)

proc newArrowSource*(batch: RecordBatch, conn: Connection): ArrowScan =
  ## Lazy view source over a single RecordBatch: registration converts only the
  ## schema and an empty slice; each scan converts one window at a time.
  makeArrowScan(batch.schema, @[batch], conn)

proc newArrowSource*(table: ArrowTable, conn: Connection): ArrowScan =
  ## Lazy view source over an ArrowTable. Registration keeps only the narrow
  ## batch references, the converted schema and empty-slice column metadata.
  var batches = newSeq[RecordBatch]()
  let reader = newRecordBatchReader(table)
  for batch in reader.batches:
    batches.add batch
  makeArrowScan(table.schema, batches, conn)

# ---------------------------------------------------------------------------
# Constructors
# ---------------------------------------------------------------------------

proc newMaterialized*(batch: RecordBatch, conn: Connection): QResult[Materialized] =
  ## Convert a single RecordBatch into a materialized DuckDB result.  The
  ## returned `QResult[Materialized]` satisfies the `TableSource` concept, so
  ## it can be registered directly: `conn.register(batch.newMaterialized(conn),
  ## name = "v")`.  No data is copied at scan time (see module header).
  let cSchema = exportSchema(batch.schema)
  defer: releaseSchema(cSchema)  # also when convertSchema raises
  let convSchema = convertSchema(conn.rawHandle, cSchema)
  defer: duckdb_destroy_arrow_converted_schema(convSchema.addr)
  convertBatchInto(result, conn.rawHandle, batch, convSchema)
  result.rlen = batch.nRows.int

proc newMaterialized*(table: ArrowTable, conn: Connection): QResult[Materialized] =
  ## Convert an ArrowTable (one or more RecordBatches) into a materialized
  ## DuckDB result.  See `newMaterialized(RecordBatch, Connection)`.
  ##
  ## The Arrow schema is converted to DuckDB's converted schema **once** for
  ## the whole table and shared by every batch (all batches of an ArrowTable
  ## share the identical schema), eliminating a redundant export+convert+release
  ## cycle per batch.
  # Convert from the table's schema up front, so an empty table still gets its
  # columns, and release both schemas on every path (also if a batch fails).
  let cSchema = exportSchema(table.schema)
  defer: releaseSchema(cSchema)
  let convSchema = convertSchema(conn.rawHandle, cSchema)
  defer: duckdb_destroy_arrow_converted_schema(convSchema.addr)

  let reader = newRecordBatchReader(table)
  var totalRows = 0
  for batch in reader.batches:
    convertBatchInto(result, conn.rawHandle, batch, convSchema)
    totalRows += batch.nRows.int

  if result.meta == nil:
    # No batches: convert a single 0-row batch built from the table's schema so
    # the column metadata exists and `SELECT col FROM name` resolves instead of
    # failing on an unknown column.
    let emptyBatch = newRecordBatchBuilder(table.schema).flush()
    convertBatchInto(result, conn.rawHandle, emptyBatch, convSchema)
  result.rlen = totalRows
