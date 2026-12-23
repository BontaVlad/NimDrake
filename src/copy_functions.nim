## Register Nim copy functions — custom `COPY ... TO` file formats and,
## together with a table function, `COPY ... FROM` readers.
##
## `conn.registerCopyTo("myfmt", open, write, close)` handles
## `COPY t TO 'file' (FORMAT myfmt, key value)`. `open` receives a
## `CopyContext` with the destination path, input column types, and the SQL
## options as strings, and returns the per-copy state `S` (a ref).
## `write` gets one `DataChunk` per input chunk; `close` runs once at the end.
## DuckDB's C API does not expose column names to COPY TO callbacks, so
## `CopyContext.columns` carries only logical types.
##
## DuckDB may invoke the sink from several worker threads. Calls to `write`
## are serialized by a lock owned by the registration, and `close` takes the
## same lock, so the state needs no locking of its own. If `write` raises,
## `close` is not called; the state is only released, so give it a destructor
## if it holds something like an open file. `write` must not keep
## the `DataChunk` past its return: the chunk is only borrowed. Mark the state
## ref type (and any bind-data ref type) `{.acyclic.}`: ORC cycle bookkeeping
## is thread-local and must not move between DuckDB threads.
##
## `conn.registerCopyFrom("myfmt", tableFunction)` registers a `COPY ... FROM`
## format backed by a table function built with `table_functions.newTableFunction`.
## DuckDB keeps the first copy function registered under a name and ignores
## later ones, so a format that works in both directions is registered once,
## with the table function as the `reader` of `registerCopyTo`. The table
## function must take one VARCHAR
## parameter (the file path); options arrive as named parameters declared on
## the table function, and the target table's schema is read in bind through
## `duckdb_table_function_bind_get_result_column_*` instead of adding result
## columns.
##
## Exceptions raised by the callbacks are caught and reported through the
## matching DuckDB error callback as `OperationError`; the connection stays
## usable.
import std/[tables, strformat, locks, strutils]
import /[ffi, database, types, qresult, exceptions, table_functions]

type
  CopyContext* = object ## Per-file context handed to the `open` callback.
    filePath*: string
    columns*: seq[LogicalType] ## Input column types, in COPY order.
    options*: Table[string, string] ## SQL `COPY` options as strings.

  CopyBindData {.acyclic.} = ref object of RootObj
    columns: seq[LogicalType]
    meta: ChunkMeta
    options: Table[string, string]

  CopyToBox[S: ref] {.acyclic.} = ref object of RootObj
    lock: Lock
    open: proc(ctx: CopyContext): S {.closure.}
    write: proc(state: S, chunk: DataChunk) {.closure.}
    close: proc(state: S) {.closure.}

proc destroyBox[S: ref](p: pointer) {.cdecl.} =
  registerForeignThread()
  try:
    if p != nil:
      deinitLock(cast[ptr CopyToBox[S]](p)[].lock)
      `=destroy`(cast[CopyToBox[S]](p))
  except Exception:
    discard  # destroy callback has no error channel

proc destroyState[S: ref](p: pointer) {.cdecl.} =
  registerForeignThread()
  try:
    if p != nil:
      GC_unref(cast[S](p))
  except Exception:
    discard  # destroy callback has no error channel

proc destroyBindData(p: pointer) {.cdecl.} =
  registerForeignThread()
  try:
    if p != nil:
      GC_unref(cast[CopyBindData](p))
  except Exception:
    discard  # destroy callback has no error channel

proc copyBind(info: duckdb_copy_function_bind_info) {.cdecl.} =
  registerForeignThread()
  try:
    let count = duckdb_copy_function_bind_get_column_count(info).int
    var columns = newSeq[LogicalType](count)
    for i in 0 ..< count:
      columns[i] = newLogicalType(
        duckdb_copy_function_bind_get_column_type(info, i.idx_t))

    var options = initTable[string, string]()
    let rawOptions = duckdb_copy_function_bind_get_options(info)
    if rawOptions != nil:
      let optType = duckdb_get_value_type(rawOptions)
      if optType != nil:
        let fieldCount = duckdb_struct_type_child_count(optType).int
        for i in 0 ..< fieldCount:
          let namePtr = duckdb_struct_type_child_name(optType, i.idx_t)
          var name = ""
          if namePtr != nil:
            name = ($namePtr).toLowerAscii()
            duckdb_free(cast[pointer](namePtr))
          let child = duckdb_get_struct_child(rawOptions, i.idx_t)
          if child != nil:
            if not duckdb_is_null_value(child):
              let text = duckdb_get_varchar(child)
              if text != nil:
                options[name] = $text
                duckdb_free(cast[pointer](text))
            duckdb_destroy_value(child.addr)
      duckdb_destroy_value(rawOptions.addr)

    var metaColumns = newSeq[Column](count)
    for i, lt in columns:
      metaColumns[i] = newColumn("", lt, i)
    let bindData = CopyBindData(
      columns: columns,
      meta: newChunkMeta(metaColumns),
      options: options,
    )
    GC_ref(bindData)
    duckdb_copy_function_bind_set_bind_data(
      info, cast[pointer](bindData), destroyBindData)
  except Exception as e:
    duckdb_copy_function_bind_set_error(info, callbackErrorMsg(e).cstring)

proc copyGlobalInit[S: ref](
    info: duckdb_copy_function_global_init_info) {.cdecl.} =
  registerForeignThread()
  try:
    var box {.cursor.} = cast[CopyToBox[S]](
      duckdb_copy_function_global_init_get_extra_info(info))
    var bindData {.cursor.} = cast[CopyBindData](
      duckdb_copy_function_global_init_get_bind_data(info))
    let pathPtr = duckdb_copy_function_global_init_get_file_path(info)
    let ctx = CopyContext(
      filePath: if pathPtr == nil: "" else: $pathPtr,
      columns: bindData.columns,
      options: bindData.options,
    )
    var open {.cursor.} = box.open
    let state = open(ctx)
    if state != nil:
      GC_ref(state)
    duckdb_copy_function_global_init_set_global_state(
      info, cast[pointer](state), destroyState[S])
  except Exception as e:
    duckdb_copy_function_global_init_set_error(
      info, callbackErrorMsg(e).cstring)

proc copySink[S: ref](info: duckdb_copy_function_sink_info,
                      input: duckdb_data_chunk) {.cdecl.} =
  registerForeignThread()
  try:
    var box {.cursor.} = cast[CopyToBox[S]](
      duckdb_copy_function_sink_get_extra_info(info))
    var bindData {.cursor.} = cast[CopyBindData](
      duckdb_copy_function_sink_get_bind_data(info))
    var state {.cursor.} = cast[S](
      duckdb_copy_function_sink_get_global_state(info))
    let chunk = wrapDataChunk(input, bindData.meta)
    box.lock.acquire()
    try:
      var write {.cursor.} = box.write
      write(state, chunk)
    finally:
      box.lock.release()
  except Exception as e:
    duckdb_copy_function_sink_set_error(info, callbackErrorMsg(e).cstring)

proc copyFinalize[S: ref](
    info: duckdb_copy_function_finalize_info) {.cdecl.} =
  registerForeignThread()
  try:
    var box {.cursor.} = cast[CopyToBox[S]](
      duckdb_copy_function_finalize_get_extra_info(info))
    var state {.cursor.} = cast[S](
      duckdb_copy_function_finalize_get_global_state(info))
    box.lock.acquire()
    try:
      var close {.cursor.} = box.close
      close(state)
    finally:
      box.lock.release()
  except Exception as e:
    duckdb_copy_function_finalize_set_error(
      info, callbackErrorMsg(e).cstring)

proc registerCopyTo*[S: ref](con: Connection, name: string,
    open: proc(ctx: CopyContext): S {.closure.},
    write: proc(state: S, chunk: DataChunk) {.closure.},
    close: proc(state: S) {.closure.}, reader: TableFunction = nil) =
  ## Registers `name` as a `COPY ... TO` format on `con`. With `reader` the
  ## same name also works in `COPY ... FROM` (see `registerCopyFrom`).
  ##
  ## Raises `OperationError` if DuckDB refuses the registration. A name that
  ## is already registered is not refused: DuckDB keeps the first one.
  let box = CopyToBox[S](open: open, write: write, close: close)
  initLock(box.lock)
  GC_ref(box)
  var handle = duckdb_create_copy_function()
  duckdb_copy_function_set_name(handle, name.cstring)
  duckdb_copy_function_set_extra_info(handle, cast[pointer](box), destroyBox[S])
  duckdb_copy_function_set_bind(handle, copyBind)
  duckdb_copy_function_set_global_init(handle, copyGlobalInit[S])
  duckdb_copy_function_set_sink(handle, copySink[S])
  duckdb_copy_function_set_finalize(handle, copyFinalize[S])
  if reader != nil:
    duckdb_copy_function_set_copy_from_function(handle, reader.handle)
  let state = duckdb_register_copy_function(con.rawHandle, handle)
  duckdb_destroy_copy_function(handle.addr)
  check(state, fmt"Failed to register copy function '{name}'")

proc registerCopyFrom*(con: Connection, name: string, fun: TableFunction) =
  ## Registers `name` as a `COPY ... FROM` format on `con`, backed by the
  ## table function `fun`. For a format that also writes, pass `fun` as the
  ## `reader` of `registerCopyTo` instead.
  ##
  ## Raises `OperationError` if DuckDB refuses the registration. A name that
  ## is already registered is not refused: DuckDB keeps the first one.
  var handle = duckdb_create_copy_function()
  duckdb_copy_function_set_name(handle, name.cstring)
  duckdb_copy_function_set_copy_from_function(handle, fun.handle)
  let state = duckdb_register_copy_function(con.rawHandle, handle)
  duckdb_destroy_copy_function(handle.addr)
  check(state, fmt"Failed to register copy function '{name}'")
