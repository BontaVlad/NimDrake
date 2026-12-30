## Register DuckDB **table functions** — virtual tables callable from SQL as
## `SELECT * FROM myfn(args)` — backed by plain Nim iterators or handwritten
## callbacks.
##
## **High level** — `registerTableFunction(con, myIterator)`: any `{.closure.}`
## iterator becomes a registered function in one call. Output columns and
## types are inferred from the iterator's return type (`T` for one column,
## a tuple for several; `Option[T]` yields produce nullable columns).
## Iterator parameters are the SQL call arguments (`Option[T]` params receive
## SQL NULL as `none(T)`). See the runnable example below.
##
## **Low level** — `newTableFunction` plus the `BindInfo` / `InitInfo` /
## `FunctionInfo` accessors mirror DuckDB's C API exactly, for stateful or
## multi-threaded functions that need custom bind work, per-column names, or
## cardinality hints.
##
## .. note:: `register` must run before the `Connection` executes any query
##   referencing the function, and the registration lives on the connection.
import std/[macros, strformat, times]
import /[ffi, database, types, qresult, codec, exceptions]
import /tools/wrench

runnableExamples:
  import nimdrake

  # One iterator -> a whole virtual table: params become call arguments,
  # the tuple becomes the output columns.
  iterator squares(n: int): (int, string) {.closure.} =
    for i in 0 ..< n:
      yield (i * i, if i mod 2 == 0: "even" else: "odd")

  let conn = newDatabase().connect()
  conn.registerTableFunction(squares, cardinality = 10)

  for chunk in conn.execute("SELECT * FROM squares(4);"):
    let sq = chunk.vector(0).bindAs DuckType.BigInt
    for i in 0 ..< sq.len:
      doAssert sq[i] == int64(i * i)
    let par = chunk.vector(1).bindAs DuckType.Varchar
    for i in 0 ..< par.len:
      doAssert par[i] in ["even", "odd"]

type
  FunctionInfo* = object ## Per-call runtime info handed to the main callback.
    handle*: duckdb_function_info

  TableFunctionBase* = object of RootObj ## Base for a registered table
    ## function; owns the DuckDB handle.
    name*: string
    handle*: duckdb_table_function
    bindProc: proc(info: BindInfo) {.cdecl.}
    initProc: proc(info: InitInfo) {.cdecl.}
    initLocalProc: proc(info: InitInfo) {.cdecl.}
    mainProc: proc(info: FunctionInfo, chunk: duckdb_data_chunk) {.cdecl.}
    extraData*: ref RootObj

  TableFunction* = ref object of TableFunctionBase ## A registered table
                                                ## function handle; use
                                                ## `register` to expose it.

  BindInfo* = object ## Bind-time call context: query args, output columns,
    ## and error reporting before the scan starts.
    handle*: duckdb_bind_info

  InitInfo* = object ## Init-time context — per-execution (or per-thread, for
    ## `initLocalProc`) state setup and thread limits.
    handle*: duckdb_init_info

proc `=destroy`(tf: TableFunctionBase) =
  if tf.handle != nil:
    duckdb_destroy_table_function(tf.handle.addr)
  `=destroy`(tf.name)
  `=destroy`(tf.extraData)

proc `=wasMoved`(tf: var TableFunctionBase) =
  tf.handle = nil
  tf.name = ""

proc `$`*(tf: TableFunction): string =
  ## The registered function name.
  tf.name

# ---------------------------------------------------------------------------
# BindInfo accessors
# ---------------------------------------------------------------------------

proc parameterCount*(info: BindInfo): int =
  ## Number of SQL call arguments the function was invoked with.
  duckdb_bind_get_parameter_count(info.handle).int

proc getParameter*(info: BindInfo, index: int): duckdb_value =
  ## The raw `duckdb_value` of the `index`-th call argument (0-based).
  duckdb_bind_get_parameter(info.handle, index.idx_t)

proc getNamedParameter*(info: BindInfo, name: string): duckdb_value =
  ## The raw `duckdb_value` of a named call argument (`name := ...`).
  duckdb_bind_get_named_parameter(info.handle, name.cstring)

iterator parameters*(info: BindInfo): duckdb_value =
  ## Yields every call argument as a raw `duckdb_value`.
  for idx in 0 ..< info.parameterCount:
    yield info.getParameter(idx)

proc addResultColumn*(info: BindInfo, name: string, tp: LogicalType) =
  ## Declares one output column (`name` of type `tp`) in bind order.
  duckdb_bind_add_result_column(info.handle, name.cstring, tp.handle)

proc addResultColumn*(info: BindInfo, name: string, tp: DuckType) =
  ## Declares one output column of a plain kind `tp`.
  info.addResultColumn(name, newLogicalType(tp))

proc setBindData*(info: BindInfo, data: pointer, destroy: duckdb_delete_callback_t) =
  ## Attaches caller-owned `data` to the function; DuckDB calls `destroy` when
  ## the function is no longer needed. `destroy` may run on a DuckDB worker
  ## thread, so it must call `registerForeignThread()` before touching Nim
  ## memory; prefer the `ref` overload, which does this for you.
  duckdb_bind_set_bind_data(info.handle, data, destroy)

proc releaseRef[T: ref](p: pointer) {.cdecl.} =
  ## DuckDB entry point: drops the reference moved in by the `ref` overloads of
  ## `setBindData` / `setInitData`.
  registerForeignThread()
  try:
    `=destroy`(cast[T](p))
  except Exception:
    discard  # destroy callback has no error channel

proc releaseBox[T](p: pointer) {.cdecl.} =
  ## DuckDB entry point: destroys and frees a box made by `boxShared`.
  registerForeignThread()
  let box = cast[ptr T](p)
  try:
    `=destroy`(box[])
  except Exception:
    discard  # destroy callback has no error channel
  deallocShared(box)

proc boxShared[T](data: sink T): ptr T =
  result = cast[ptr T](allocShared0(sizeof(T)))
  result[] = move(data)

proc setBindData*[T: ref](info: BindInfo, data: sink T) =
  ## Moves `data` into DuckDB's bind data; it is released when DuckDB drops it.
  duckdb_bind_set_bind_data(info.handle, cast[pointer](data), releaseRef[T])
  wasMoved(data)

proc setBindData*[T: object](info: BindInfo, data: sink T) =
  ## Moves `data` into a shared-heap box owned by DuckDB (no ref, so no ORC
  ## cycle bookkeeping on DuckDB threads). Read it back with
  ## `cast[ptr T](getBindData())`.
  duckdb_bind_set_bind_data(info.handle, boxShared(data), releaseBox[T])

proc setCardinality*(info: BindInfo, cardinality: int, isExact: bool) =
  ## Hints the planner about the result row count; `isExact` marks it precise.
  # The only planner hint in the v1 C API; column statistics need the v2
  # stats callback (DuckDB >= 2.1). Notes in table_scan.nim.
  duckdb_bind_set_cardinality(info.handle, cardinality.idx_t, isExact)

proc setError*(info: BindInfo, msg: string) =
  ## Fails bind-time validation with `msg`; the statement is rejected.
  duckdb_bind_set_error(info.handle, msg.cstring)

# ---------------------------------------------------------------------------
# InitInfo accessors
# ---------------------------------------------------------------------------

proc getBindData*(info: InitInfo): pointer =
  ## The `data` pointer previously passed to `setBindData` on this function.
  duckdb_init_get_bind_data(info.handle)

proc setInitData*(info: InitInfo, data: pointer, destroy: duckdb_delete_callback_t) =
  ## Attaches per-execution state `data`; freed via `destroy` at the end. See
  ## the pointer overload of `setBindData` about `destroy`; prefer the `ref`
  ## overload.
  duckdb_init_set_init_data(info.handle, data, destroy)

proc setInitData*[T: ref](info: InitInfo, data: sink T) =
  ## Moves `data` into DuckDB's init data; it is released when DuckDB drops it.
  duckdb_init_set_init_data(info.handle, cast[pointer](data), releaseRef[T])
  wasMoved(data)

proc setInitData*[T: object](info: InitInfo, data: sink T) =
  ## Moves `data` into a shared-heap box owned by DuckDB (see the object
  ## overload of `setBindData`). Read it back with `cast[ptr T](getInitData())`.
  duckdb_init_set_init_data(info.handle, boxShared(data), releaseBox[T])

proc columnCount*(info: InitInfo): int =
  ## Number of columns the query actually requested (projection pushdown).
  duckdb_init_get_column_count(info.handle).int

proc columnIndex*(info: InitInfo, col: int): int =
  ## Maps a projected column position `col` back to the original column index.
  duckdb_init_get_column_index(info.handle, col.idx_t).int

proc setMaxThreads*(info: InitInfo, maxThreads: int) =
  ## Caps the worker threads DuckDB may spawn for this function.
  duckdb_init_set_max_threads(info.handle, maxThreads.idx_t)

proc setError*(info: InitInfo, msg: string) =
  ## Fails initialization with `msg`; the query is rejected.
  duckdb_init_set_error(info.handle, msg.cstring)

# ---------------------------------------------------------------------------
# FunctionInfo accessors
# ---------------------------------------------------------------------------

proc getBindData*(info: FunctionInfo): pointer =
  ## The bind-time `data` from `setBindData`, live while rows are produced.
  duckdb_function_get_bind_data(info.handle)

proc getInitData*(info: FunctionInfo): pointer =
  ## The per-execution state from `setInitData` on `InitInfo`.
  duckdb_function_get_init_data(info.handle)

proc getLocalInitData*(info: FunctionInfo): pointer =
  ## The per-thread state from `initLocalProc`; `nil` if no local init used.
  duckdb_function_get_local_init_data(info.handle)

proc setError*(info: FunctionInfo, msg: string) =
  ## Fails the current chunk with `msg`; the query aborts with the message.
  duckdb_function_set_error(info.handle, msg.cstring)

# ---------------------------------------------------------------------------
# Internal callback wrappers
#
# These trampolines (plus `releaseRef`) are the only places DuckDB enters a
# table function, so they are where DuckDB's worker threads get registered
# with Nim's allocator. Everything built on `newTableFunction` (table_scan,
# narrow_table_scan, registerTableFunction) goes through them.
# ---------------------------------------------------------------------------

proc destroyExtraInfo(p: pointer) {.cdecl.} =
  registerForeignThread()
  try:
    if p != nil:
      GC_unref(cast[ref RootObj](p))
  except Exception:
    discard  # destroy callback has no error channel

proc tableBind(info: duckdb_bind_info) {.cdecl.} =
  registerForeignThread()
  try:
    let tf = cast[ptr TableFunctionBase](duckdb_bind_get_extra_info(info))
    if tf[].bindProc != nil:
      tf[].bindProc(BindInfo(handle: info))
  except Exception as e:
    duckdb_bind_set_error(info, callbackErrorMsg(e).cstring)

proc tableInit(info: duckdb_init_info) {.cdecl.} =
  registerForeignThread()
  try:
    let tf = cast[ptr TableFunctionBase](duckdb_init_get_extra_info(info))
    if tf[].initProc != nil:
      tf[].initProc(InitInfo(handle: info))
  except Exception as e:
    duckdb_init_set_error(info, callbackErrorMsg(e).cstring)

proc tableLocalInit(info: duckdb_init_info) {.cdecl.} =
  registerForeignThread()
  try:
    let tf = cast[ptr TableFunctionBase](duckdb_init_get_extra_info(info))
    if tf[].initLocalProc != nil:
      tf[].initLocalProc(InitInfo(handle: info))
  except Exception as e:
    duckdb_init_set_error(info, callbackErrorMsg(e).cstring)

proc tableMain(info: duckdb_function_info, chunk: duckdb_data_chunk) {.cdecl.} =
  registerForeignThread()
  try:
    let tf = cast[ptr TableFunctionBase](duckdb_function_get_extra_info(info))
    if tf[].mainProc != nil:
      tf[].mainProc(FunctionInfo(handle: info), chunk)
  except Exception as e:
    duckdb_function_set_error(info, callbackErrorMsg(e).cstring)

# ---------------------------------------------------------------------------
# Low-level table function construction
# ---------------------------------------------------------------------------

proc newTableFunction*(
    name: string,
    parameters: seq[LogicalType] = @[],
    bindProc: proc(info: BindInfo) {.cdecl.} = nil,
    initProc: proc(info: InitInfo) {.cdecl.} = nil,
    initLocalProc: proc(info: InitInfo) {.cdecl.} = nil,
    mainProc: proc(info: FunctionInfo, chunk: duckdb_data_chunk) {.cdecl.} = nil,
    extraData: ref RootObj = nil,
    projectionPushdown: bool = false,
): TableFunction =
  ## Low-level constructor for a DuckDB table function. Most callers should
  ## prefer `registerTableFunction`; this exists for stateful functions that
  ## need custom `bindProc` / `initProc` / `mainProc` implementations with the
  ## `BindInfo` / `InitInfo` / `FunctionInfo` accessors.
  ##
  ## The owner is responsible for registering via `register` and, if
  ## `extraData` is set, for keeping it alive for the function's lifetime.
  result = TableFunction(
    name: name,
    handle: duckdb_create_table_function(),
    bindProc: bindProc,
    initProc: initProc,
    initLocalProc: initLocalProc,
    mainProc: mainProc,
    extraData: extraData,
  )
  duckdb_table_function_set_name(result.handle, name.cstring)

  for param in parameters:
    duckdb_table_function_add_parameter(result.handle, param.handle)

  GC_ref(result)
  duckdb_table_function_set_extra_info(
    result.handle, cast[pointer](result), destroyExtraInfo)
  duckdb_table_function_set_bind(result.handle, tableBind)
  duckdb_table_function_set_init(result.handle, tableInit)
  duckdb_table_function_set_local_init(result.handle, tableLocalInit)
  duckdb_table_function_set_function(result.handle, tableMain)

  duckdb_table_function_supports_projection_pushdown(result.handle, projectionPushdown)

proc register*(con: Connection, fun: TableFunction) =
  ## Registers `fun` on `con` so SQL can call it. Raises `OperationError` if
  ## the name collides or the registration fails.
  check(
    duckdb_register_table_function(con.rawHandle, fun.handle),
    fmt"Failed to register table function '{fun.name}'",
  )

# ---------------------------------------------------------------------------
# registerTableFunction macro — closure iterator → DuckDB table function
# ---------------------------------------------------------------------------

{.push warning[Deprecated]: off.}
macro registerTableFunction*(con: typed, iterSym: typed,
    extraArgs: varargs[untyped]): untyped =
  ## Turns a `{.closure.}` iterator into a registered table function:
  ##
  ## .. code-block:: nim
  ##
  ##    conn.registerTableFunction(myIter, cardinality = 200)
  ##
  ## The iterator's parameters become the SQL call arguments (positional, or
  ## named with `named = true`), and its return type defines the output
  ## columns: a plain type for one column, a tuple for several, `Option[T]`
  ## for nullable columns. Optional macro arguments:
  ##
  ## - `cardinality = N` — planner hint for the row count (with `exact = true`
  ##   to mark it precise).
  ## - `named = true` — accept `fn(param := val)` call syntax.
  ## - `columnNames = @["a", "b"]` — override the derived column names.
  ## - `localInit = myInitProc` — a per-thread initialization callback.
  ##
  ## Raises a compile-time error if `iterSym` is not a non-generic `{.closure.}`
  ## iterator.
  ##
  ## Exception contract: an exception raised by the iterator (during bind, init
  ## or row production) is reported through the matching DuckDB error callback
  ## as `OperationError`. A `Defect` is reported as `<DefectName>: <msg>` when
  ## built with `--panics:off` (the default); `--panics:on` still aborts.
  proc getter(nmt: string, val: NimNode): NimNode =
    case nmt
    of "bool": newCall(bindSym"duckdb_get_bool", val)
    of "int8": newCall(bindSym"duckdb_get_int8", val)
    of "int16": newCall(bindSym"duckdb_get_int16", val)
    of "int32": newCall(bindSym"duckdb_get_int32", val)
    of "int64": newCall(bindSym"duckdb_get_int64", val)
    of "int": nnkCall.newTree(ident"int",
      newCall(bindSym"duckdb_get_int64", val))
    of "uint8", "byte": newCall(bindSym"duckdb_get_uint8", val)
    of "uint16": newCall(bindSym"duckdb_get_uint16", val)
    of "uint32": newCall(bindSym"duckdb_get_uint32", val)
    of "uint64": newCall(bindSym"duckdb_get_uint64", val)
    # `uint` is 32-bit on 32-bit targets: convert explicitly, like `int` above.
    of "uint": nnkCall.newTree(ident"uint",
      newCall(bindSym"duckdb_get_uint64", val))
    of "float32": nnkCast.newTree(ident"float32",
      newCall(bindSym"duckdb_get_float", val))
    of "float64", "float": nnkCast.newTree(ident"float64",
      newCall(bindSym"duckdb_get_double", val))
    of "string": newCall(bindSym"takeDuckVarchar",
      newCall(bindSym"duckdb_get_varchar", val))
    of "DateTime": newCall(bindSym"DateTime", newCall(bindSym"fromTimestamp",
      newDotExpr(newCall(bindSym"duckdb_get_timestamp", val), ident"micros")))
    of "Time": newCall(bindSym"fromDuckTime",
      newDotExpr(newCall(bindSym"duckdb_get_time", val), ident"micros"))
    else:
      error("unsupported bind-param type: " & nmt, val)

  let iterDef = iterSym.getImpl
  if iterDef.kind != nnkIteratorDef:
    error("registerTableFunction expects an iterator; got " & $iterDef.kind, iterSym)
  if iterDef[2].kind != nnkEmpty:
    error("registerTableFunction iterators cannot be generic.", iterSym)

  let pragmaNode = iterDef[4]
  proc hasClosurePragma(node: NimNode): bool =
    for ch in node:
      let s = if ch.kind == nnkIdent: ch.strVal elif ch.kind == nnkSym: ch.strVal else: ""
      if s == "closure": return true



  let hasClosure = pragmaNode.kind == nnkPragma and hasClosurePragma(pragmaNode)
  if not hasClosure:
    error("registerTableFunction requires a {.closure.} iterator.", iterSym)

  let formalParams = iterDef[3]
  let nameStr = iterSym.strVal

  let retTypeNode = formalParams[0]
  if retTypeNode.kind == nnkEmpty:
    error("registerTableFunction iterator must have a return type.", iterSym)

  let retTypeInst = getTypeInst(retTypeNode)

  type ColSpec = tuple
    name: string
    ktNode: NimNode
    fieldIdx: int
    isOption: bool

  proc extractCol(fieldType: NimNode, name: string, idx: int): ColSpec =
    let tinst = getTypeInst(fieldType)
    if tinst.kind == nnkBracketExpr and tinst[0].strVal == "Option":
      let innerNode = tinst[1]
      let ktn = duckTypeDotExpr(getTypeInst(innerNode))
      result = (name, ktn, idx, true)
    else:
      let ktn = duckTypeDotExpr(tinst)
      result = (name, ktn, idx, false)

  var outCols: seq[ColSpec]

  if retTypeInst.kind in {nnkTupleConstr, nnkTupleTy}:
    for i, child in retTypeInst:
      if child.kind == nnkIdentDefs:
        let fieldName = $child[0]
        outCols.add(extractCol(child[1], fieldName, i))
      else:
        outCols.add(extractCol(child, "col" & $i, i))
  else:
    outCols.add(extractCol(retTypeInst, nameStr, 0))

  let isMultiCol = outCols.len > 1

  var cardinalityExpr: NimNode = nil
  var cardinalityExact = false
  var namedParams = false
  var localInitExpr: NimNode = nil
  var columnNamesExpr: NimNode = nil

  for arg in extraArgs:
    if arg.kind == nnkExprEqExpr:
      let key = if arg[0].kind == nnkIdent: arg[0].strVal else: ""
      if key == "cardinality":
        cardinalityExpr = arg[1]
      elif key == "exact":
        cardinalityExact = arg[1].kind == nnkIdent and arg[1].strVal == "true"
      elif key == "named":
        namedParams = arg[1].kind == nnkIdent and arg[1].strVal == "true"
      elif key == "columnNames":
        columnNamesExpr = arg[1]
      elif key == "localInit":
        localInitExpr = arg[1]

  if columnNamesExpr != nil and columnNamesExpr.kind == nnkPrefix and
     columnNamesExpr[0].kind == nnkIdent and columnNamesExpr[0].strVal == "@" and
     columnNamesExpr[1].kind == nnkBracket:
    let namesNode = columnNamesExpr[1]
    for i in 0 ..< min(outCols.len, namesNode.len):
      if namesNode[i].kind == nnkStrLit:
        let newName = namesNode[i].strVal
        outCols[i].name = newName

  type Param = tuple[
    sym: NimNode, kt: NimNode, innerType: string,
    isOption: bool, typeNode: NimNode]
  var params: seq[Param]
  for j in 1 ..< formalParams.len:
    let id = formalParams[j]
    if id[^1].kind != nnkEmpty:
      error("registerTableFunction iterator params cannot have default values.", id)
    let tyNode = getTypeInst(id[^2])
    var kt: NimNode
    var innerT: string
    var isOpt = false
    if tyNode.kind == nnkBracketExpr and tyNode[0].strVal == "Option":
      let innerNode = tyNode[1]          # original (e.g. "int")
      kt = duckTypeDotExpr(getTypeInst(innerNode))
      innerT = repr(innerNode)
      isOpt = true
    else:
      kt = duckTypeDotExpr(tyNode)
      innerT = repr(tyNode)
    for k in 0 ..< id.len - 2:
      params.add((id[k], kt, innerT, isOpt, tyNode))

  let
    bindDataName = genSym(nskType, "BindData")
    initDataName = genSym(nskType, "InitData")
    bindProcName = genSym(nskProc, "bindProc")
    initProcName = genSym(nskProc, "initProc")
    mainProcName = genSym(nskProc, "mainProc")
    # One symbol per generated proc: a shared param sym gets a single type.
    bindInfoArg = genSym(nskParam, "info")
    initInfoArg = genSym(nskParam, "info")
    mainInfoArg = genSym(nskParam, "info")
    tfName = genSym(nskLet, "tf_")

  result = newStmtList()

  # --- BindData type ---
  var bindFields = newSeq[NimNode]()
  for p in params:
    bindFields.add(newIdentDefs(ident p.sym.strVal, p.typeNode))

  result.add(nnkTypeSection.newTree(
    nnkTypeDef.newTree(
      bindDataName,
      newEmptyNode(),
      nnkRefTy.newTree(nnkObjectTy.newTree(
        newEmptyNode(),
        newEmptyNode(),
        nnkRecList.newTree(bindFields))))))

  # --- Bind proc ---
  var bindBody = newStmtList(
    newLetStmt(ident"info", newDotExpr(bindInfoArg, ident"handle")))
  bindBody.add(newVarStmt(ident"data",
    nnkCall.newTree(newDotExpr(bindDataName, ident"new"))))

  # Read each parameter
  for i, p in params:
    let valId = genSym(nskLet, "paramVal")
    if namedParams:
      bindBody.add(newLetStmt(valId,
        newCall(bindSym"duckdb_bind_get_named_parameter", ident"info",
          newDotExpr(newLit p.sym.strVal, ident"cstring"))))
    else:
      bindBody.add(newLetStmt(valId,
        newCall(bindSym"duckdb_bind_get_parameter", ident"info",
          newCall(bindSym"idx_t", newLit i))))

    let isNullCheck = newCall(bindSym"duckdb_is_null_value", valId)
    let field = newDotExpr(ident"data", ident p.sym.strVal)

    if p.isOption:
      bindBody.add(
        nnkIfStmt.newTree(
          nnkElifBranch.newTree(isNullCheck,
            newStmtList(
              nnkAsgn.newTree(field,
                nnkCall.newTree(ident"none", ident p.innerType)))),
          nnkElse.newTree(
            newStmtList(
              nnkAsgn.newTree(field,
                nnkCall.newTree(ident"some",
                  getter(p.innerType, valId)))))))
    else:
      bindBody.add(
        nnkIfStmt.newTree(
          nnkElifBranch.newTree(isNullCheck,
            newStmtList(
              newCall(bindSym"duckdb_destroy_value",
                nnkPrefix.newTree(ident"addr", valId)),
              newCall(bindSym"duckdb_bind_set_error", ident"info",
                newLit("parameter " & $i & " is NULL but type is not Option[" &
                  p.innerType & "]")),
              nnkReturnStmt.newTree(newEmptyNode())))))
      bindBody.add(
        nnkAsgn.newTree(field, getter(p.innerType, valId)))

    bindBody.add(newCall(bindSym"duckdb_destroy_value",
      nnkPrefix.newTree(ident"addr", valId)))

  for i, col in outCols:
    bindBody.add(newCall(bindSym"duckdb_bind_add_result_column",
      ident"info",
      newDotExpr(newLit col.name, ident"cstring"),
      newDotExpr(newCall(bindSym"newLogicalType", col.ktNode), ident"handle")))

  if cardinalityExpr != nil:
    bindBody.add(newCall(bindSym"duckdb_bind_set_cardinality",
      ident"info",
      nnkCall.newTree(ident"idx_t", cardinalityExpr),
      if cardinalityExact: ident"true" else: ident"false"))

  # Transfer the sole owning reference to DuckDB.
  bindBody.add(newCall(bindSym"setBindData", bindInfoArg,
    newCall(bindSym"move", ident"data")))

  result.add(newProc(
    name = bindProcName,
    params = [newEmptyNode(),
      newIdentDefs(bindInfoArg, bindSym"BindInfo")],
    body = bindBody,
    pragmas = nnkPragma.newTree(ident"cdecl")))

  # --- InitData type ---
  # The stored closure iterator takes the original iterator's parameters;
  # mainProc passes the bind-time arguments on every call. The wrapper below
  # therefore captures no initProc locals (only its own parameters and the
  # user iterator), so no per-call colonup indirection is needed to read them.
  var iterFormal = nnkFormalParams.newTree(copyNimTree(retTypeNode))
  for i, p in params:
    iterFormal.add(newIdentDefs(ident("p" & $i), copyNimTree(p.typeNode)))
  let iterTy = nnkIteratorTy.newTree(
    iterFormal,
    nnkPragma.newTree(ident"closure"))

  result.add(nnkTypeSection.newTree(
    nnkTypeDef.newTree(
      initDataName,
      newEmptyNode(),
       nnkRefTy.newTree(nnkObjectTy.newTree(
         newEmptyNode(),
         newEmptyNode(),
         nnkRecList.newTree(
           newIdentDefs(ident"iter", iterTy),
           newIdentDefs(ident"projectionPositions",
             nnkBracketExpr.newTree(ident"seq", ident"int"))))))))

  # --- Init proc ---
  var initBody = newStmtList(
    newLetStmt(ident"info", newDotExpr(initInfoArg, ident"handle")))

  initBody.add(newLetStmt(
    nnkPragmaExpr.newTree(
      ident"bindData", nnkPragma.newTree(ident"cursor")),
    nnkCast.newTree(bindDataName,
      newCall(bindSym"duckdb_init_get_bind_data", ident"info"))))

  # The iterator is shared by every main callback for this execution.
  initBody.add(newCall(bindSym"duckdb_init_set_max_threads", ident"info",
    nnkCall.newTree(ident"idx_t", newLit 1)))

  # ── One state machine per value, not two ──────────────────────────────
  # Storing the user's closure iterator directly would avoid the adapter
  # iterator entirely, but Nim 2.4 miscompiles converting a closure-iterator
  # symbol to a value inside a nested proc (here initProc when registration
  # happens in a proc/test template): it emits the raw state-machine pointer
  # where a (proc, env) pair is expected. When the iterator body references
  # only globals and its own locals, we instead clone that body into a local
  # iterator defined right here and store that: one state machine, no adapter.
  # Iterators that capture an enclosing routine's variables, or contain nested
  # routines, keep the forwarding adapter.
  var iterValueSym: NimNode

  var declSyms: seq[NimNode] = @[]
  var unsafeClone = false
  proc isDecl(n: NimNode): bool =
    for d in declSyms:
      if d == n: return true
    return false
  proc collectDecls(n: NimNode, root: bool) =
    case n.kind
    of nnkIdentDefs:
      for i in 0 ..< n.len - 2:
        if n[i].kind == nnkSym: declSyms.add n[i]
      collectDecls(n[^2], false)
      collectDecls(n[^1], false)
    of nnkVarTuple:
      for i in 0 ..< n.len - 1:
        if n[i].kind == nnkSym: declSyms.add n[i]
      collectDecls(n[^1], false)
    of nnkForStmt:
      for i in 0 ..< n.len - 2:
        if n[i].kind == nnkSym: declSyms.add n[i]
      for i in n.len - 2 ..< n.len: collectDecls(n[i], false)
    else:
      if n.kind in RoutineNodes and not root:
        unsafeClone = true
      for ch in n: collectDecls(ch, false)
  proc checkRefs(n: NimNode, root: bool) =
    if unsafeClone: return
    case n.kind
    of nnkSym:
      let k = n.symKind
      if k in {nskVar, nskLet, nskParam, nskForVar, nskTemp, nskResult}:
        if not isDecl(n) and k != nskResult:
          let ow = n.owner
          if ow != nil and ow.kind == nnkSym and
             ow.symKind in {nskProc, nskFunc, nskMethod, nskIterator,
                            nskConverter, nskMacro, nskTemplate}:
            unsafeClone = true  # captured from an enclosing routine
      elif k in {nskProc, nskFunc, nskMethod, nskIterator, nskConverter,
                 nskMacro, nskTemplate}:
        if not isDecl(n):
          let ow = n.owner
          if ow != nil and ow.kind == nnkSym and
             ow.symKind in {nskProc, nskFunc, nskMethod, nskIterator,
                            nskConverter, nskMacro, nskTemplate}:
            unsafeClone = true  # references an enclosing routine
    else:
      if n.kind in RoutineNodes and not root:
        unsafeClone = true
      for ch in n: checkRefs(ch, false)

  collectDecls(iterDef, true)
  checkRefs(iterDef, true)

  if not unsafeClone:
    let cloneName = genSym(nskIterator, "iterClone")
    var mapping: seq[(NimNode, NimNode)] = @[]
    var counter = 0
    proc mappedIdent(old: NimNode): NimNode =
      for (o, nw) in mapping:
        if o == old: return nw
      inc counter
      result = ident("nd" & $counter & "_" & old.strVal)
      mapping.add((old, result))
    for d in declSyms:
      discard mappedIdent(d)
    proc lookupIdent(n: NimNode): NimNode =
      for (o, nw) in mapping:
        if o == n: return nw
      return nil
    proc rebuild(n: NimNode): NimNode =
      case n.kind
      of nnkSym:
        let m = lookupIdent(n)
        if m != nil: return m
        result = copyNimTree(n)
      of nnkHiddenSubConv, nnkHiddenStdConv, nnkHiddenAddr, nnkHiddenDeref:
        # Compiler-inserted conversion / address-of; sem re-inserts them once
        # the renamed identifiers are typed again.
        return rebuild(n[^1])
      of nnkIdentDefs:
        result = newTree(nnkIdentDefs)
        for i in 0 ..< n.len:
          if i < n.len - 2 and n[i].kind == nnkSym and lookupIdent(n[i]) != nil:
            result.add lookupIdent(n[i])
          else:
            result.add rebuild(n[i])
      of nnkForStmt:
        result = newTree(nnkForStmt)
        for i in 0 ..< n.len:
          if i < n.len - 2 and n[i].kind == nnkSym and lookupIdent(n[i]) != nil:
            result.add lookupIdent(n[i])
          else:
            result.add rebuild(n[i])
      of nnkVarTuple:
        result = newTree(nnkVarTuple)
        for i in 0 ..< n.len:
          if i < n.len - 1 and n[i].kind == nnkSym and lookupIdent(n[i]) != nil:
            result.add lookupIdent(n[i])
          else:
            result.add rebuild(n[i])
      else:
        if n.len == 0: return copyNimTree(n)
        result = newTree(n.kind)
        for ch in n: result.add rebuild(ch)
    let clonedIter = rebuild(iterDef)
    clonedIter[0] = cloneName
    initBody.add(clonedIter)
    iterValueSym = cloneName
  else:
    # Adapter: takes the parameters and forwards them to the user iterator.
    # It captures no initProc locals, so each call does not chase
    # `colonup -> bindData -> field`.
    let wrapperSym = genSym(nskIterator, "wrapper")
    var wrapperFormal = nnkFormalParams.newTree(copyNimTree(retTypeNode))
    var forCallArgs = newSeq[NimNode]()
    for i, p in params:
      let wparam = genSym(nskParam, "a" & $i)
      wrapperFormal.add(newIdentDefs(wparam, copyNimTree(p.typeNode)))
      forCallArgs.add(wparam)
    let forVal = genSym(nskForVar, "val")
    let forStmt = nnkForStmt.newTree(
      forVal,
      newCall(iterSym, forCallArgs),
      newStmtList(nnkYieldStmt.newTree(forVal)))
    let wrapperIter = nnkIteratorDef.newTree(
      wrapperSym,
      newEmptyNode(),
      newEmptyNode(),
      wrapperFormal,
      nnkPragma.newTree(ident"closure"),
      newEmptyNode(),
      forStmt)
    initBody.add(wrapperIter)
    iterValueSym = wrapperSym

  let projectionCountSym = genSym(nskLet, "projectionCount")
  initBody.add(newLetStmt(projectionCountSym,
    newCall(bindSym"int",
      newCall(bindSym"duckdb_init_get_column_count", ident"info"))))
  initBody.add(newVarStmt(ident"positions",
    nnkCall.newTree(
      nnkBracketExpr.newTree(ident"newSeq", ident"int"),
      newLit outCols.len)))
  initBody.add(nnkForStmt.newTree(
    ident"p",
    nnkInfix.newTree(ident"..<", newLit 0,
      newDotExpr(ident"positions", ident"len")),
    nnkAsgn.newTree(
      nnkBracketExpr.newTree(ident"positions", ident"p"), newLit(-1))))
  initBody.add(nnkForStmt.newTree(
    ident"p",
    nnkInfix.newTree(ident"..<", newLit 0, projectionCountSym),
    nnkAsgn.newTree(
      nnkBracketExpr.newTree(ident"positions",
        newCall(bindSym"int",
          newCall(bindSym"duckdb_init_get_column_index", ident"info",
            nnkCall.newTree(ident"idx_t", ident"p")))),
      ident"p")))

  initBody.add(newVarStmt(ident"data",
    nnkObjConstr.newTree(
       initDataName,
       nnkExprColonExpr.newTree(ident"iter", iterValueSym),
       nnkExprColonExpr.newTree(ident"projectionPositions", ident"positions"))))

  initBody.add(newCall(bindSym"setInitData", initInfoArg,
    newCall(bindSym"move", ident"data")))

  result.add(newProc(
    name = initProcName,
    params = [newEmptyNode(),
      newIdentDefs(initInfoArg, bindSym"InitInfo")],
    body = initBody,
    pragmas = nnkPragma.newTree(ident"cdecl")))

  # --- Main proc ---
  let rawSym = ident"rawChunk"
  let itSym = genSym(nskVar, "it")
  let countSym = genSym(nskVar, "count")

  var mainBody = newStmtList(
    newLetStmt(ident"info", newDotExpr(mainInfoArg, ident"handle")))

  # The InitData ref contains the closure iterator, so ORC treats it as cyclic.
  # Borrow the ref on DuckDB threads; an owning local can register its rootIdx
  # in one thread's cycle-root array before destroyInit runs on another thread.
  mainBody.add(newLetStmt(
    nnkPragmaExpr.newTree(
      ident"initData", nnkPragma.newTree(ident"cursor")),
    nnkCast.newTree(initDataName,
      newCall(bindSym"duckdb_function_get_init_data", ident"info"))))

  # `.cursor`: borrow the iterator without owning a ref to its closure env.
  # mainProc runs on a DuckDB worker thread; an owning copy would incRef the
  # env here and decRef it at scope end. The non-last decrement calls
  # registerCycle(), writing rootIdx into the worker's thread-local ORC roots.
  # destroyInit later runs on the Nim thread and calls unregisterCycle() with
  # that rootIdx against a different roots array -> SIGSEGV.
  mainBody.add(newVarStmt(
    nnkPragmaExpr.newTree(itSym, nnkPragma.newTree(ident"cursor")),
    newDotExpr(ident"initData", ident"iter")))

  # Bind-time arguments are immutable for the whole scan: read them once per
  # chunk, then pass them to the stored closure iterator on each call.
  let bindDataSym = genSym(nskLet, "bindData")
  mainBody.add(newLetStmt(bindDataSym,
    nnkCast.newTree(bindDataName,
      newCall(bindSym"duckdb_function_get_bind_data", ident"info"))))
  var argSyms = newSeq[NimNode]()
  for p in params:
    let argSym = genSym(nskLet, "arg")
    argSyms.add(argSym)
    mainBody.add(newLetStmt(argSym,
      newDotExpr(bindDataSym, ident p.sym.strVal)))

  proc iterCall(): NimNode =
    result = newCall(itSym)
    for a in argSyms: result.add(a)

  let sizeSym = genSym(nskLet, "size")
  mainBody.add(newLetStmt(sizeSym,
    newCall(bindSym"int",
      newCall(bindSym"duckdb_vector_size"))))

  if not isMultiCol:
    # ── Single-column fast path ──
    let col = outCols[0]
    let retKt = col.ktNode
    let outVecSym = genSym(nskVar, "outVec")
    let valSym = genSym(nskLet, "val")

    let outVecRaw = genSym(nskLet, "outVecRaw")
    mainBody.add(newLetStmt(outVecRaw,
      newCall(bindSym"duckdb_data_chunk_get_vector",
        rawSym, newCall(bindSym"idx_t", newLit 0))))
    mainBody.add(newVarStmt(outVecSym,
      newCall(nnkBracketExpr.newTree(bindSym"initVector", retKt),
        outVecRaw, sizeSym)))

    mainBody.add(newVarStmt(countSym, newLit 0))
    let whle = nnkWhileStmt.newTree(
      nnkInfix.newTree(ident"<", countSym, sizeSym),
      newStmtList())
    let loopBody = whle[1]
    loopBody.add(newLetStmt(valSym, iterCall()))
    loopBody.add(nnkIfStmt.newTree(
      nnkElifBranch.newTree(
        newCall(bindSym"finished", itSym),
        nnkBreakStmt.newTree(newEmptyNode()))))

    if col.isOption:
      loopBody.add(nnkIfStmt.newTree(
        nnkElifBranch.newTree(
          newDotExpr(valSym, ident"isSome"),
          newStmtList(
            nnkAsgn.newTree(
              nnkBracketExpr.newTree(outVecSym, countSym),
              newDotExpr(valSym, ident"get")))),
        nnkElse.newTree(
          newStmtList(
            newCall(newDotExpr(outVecSym, ident"setNull"), countSym)))))
    else:
      loopBody.add(nnkAsgn.newTree(
        nnkBracketExpr.newTree(outVecSym, countSym), valSym))

    loopBody.add(newCall(ident"inc", countSym))
    let tryBody = newStmtList(whle)
    mainBody.add(nnkTryStmt.newTree(tryBody,
      nnkExceptBranch.newTree(bindSym"Exception", newStmtList(
        newCall(bindSym"duckdb_function_set_error",
          ident"info",
          newDotExpr(newCall(bindSym"callbackErrorMsg",
            newCall(bindSym"getCurrentException")),
            ident"cstring"))))))
    mainBody.add(newCall(bindSym"duckdb_data_chunk_set_size",
      rawSym, nnkCall.newTree(ident"idx_t", countSym)))

  else:
    # ── Multi-column direct-write path ──
    # Projection positions are resolved once in init and retained in InitData.
    # Bind only vectors requested by DuckDB before consuming the iterator. This
    # avoids the old chunk-sized tuple buffer and its second traversal.
    # The iterator still constructs the full tuple for each row. Profiling of
    # bench_callbacks/table_projected attributes this dispatch to wrapper.
    var posSyms: seq[NimNode]
    var vecSyms: seq[NimNode]
    for i, col in outCols:
      let posSym = genSym(nskLet, "pos" & $i)
      posSyms.add(posSym)
      mainBody.add(newLetStmt(posSym,
        nnkBracketExpr.newTree(
          newDotExpr(ident"initData", ident"projectionPositions"),
          newLit i)))

      let vecSym = genSym(nskVar, "v" & $i)
      vecSyms.add(vecSym)
      mainBody.add(nnkVarSection.newTree(
        newIdentDefs(vecSym,
          nnkBracketExpr.newTree(bindSym"Vector", col.ktNode),
          newEmptyNode())))
      mainBody.add(nnkIfStmt.newTree(
        nnkElifBranch.newTree(
          nnkInfix.newTree(ident">=", posSym, newLit 0),
          newStmtList(nnkAsgn.newTree(vecSym,
            newCall(nnkBracketExpr.newTree(bindSym"initVector", col.ktNode),
              newCall(bindSym"duckdb_data_chunk_get_vector", rawSym,
                newCall(bindSym"idx_t", posSym)), sizeSym))))))

    mainBody.add(newVarStmt(countSym, newLit 0))
    let whleDirect = nnkWhileStmt.newTree(
      nnkInfix.newTree(ident"<", countSym, sizeSym), newStmtList())
    let directBody = whleDirect[1]
    let valSym = genSym(nskLet, "val")
    directBody.add(newLetStmt(valSym, iterCall()))
    directBody.add(nnkIfStmt.newTree(
      nnkElifBranch.newTree(
        newCall(bindSym"finished", itSym),
        nnkBreakStmt.newTree(newEmptyNode()))))
    for i, col in outCols:
      let colVal = nnkBracketExpr.newTree(valSym, newLit col.fieldIdx)
      let write = newStmtList()
      if col.isOption:
        write.add(nnkIfStmt.newTree(
          nnkElifBranch.newTree(
            newDotExpr(colVal, ident"isSome"),
            newStmtList(nnkAsgn.newTree(
              nnkBracketExpr.newTree(vecSyms[i], countSym),
              newDotExpr(colVal, ident"get")))),
          nnkElse.newTree(newStmtList(newCall(
            newDotExpr(vecSyms[i], ident"setNull"), countSym)))))
      else:
        write.add(nnkAsgn.newTree(
          nnkBracketExpr.newTree(vecSyms[i], countSym), colVal))
      directBody.add(nnkIfStmt.newTree(
        nnkElifBranch.newTree(
          nnkInfix.newTree(ident">=", posSyms[i], newLit 0), write)))
    directBody.add(newCall(ident"inc", countSym))
    mainBody.add(nnkTryStmt.newTree(whleDirect,
      nnkExceptBranch.newTree(bindSym"Exception", newStmtList(
        newCall(bindSym"duckdb_function_set_error", ident"info",
          newDotExpr(newCall(bindSym"callbackErrorMsg",
            newCall(bindSym"getCurrentException")),
            ident"cstring"))))))
    mainBody.add(newCall(bindSym"duckdb_data_chunk_set_size", rawSym,
      nnkCall.newTree(ident"idx_t", countSym)))

  result.add(newProc(
    name = mainProcName,
    params = [newEmptyNode(),
      newIdentDefs(mainInfoArg, bindSym"FunctionInfo"),
      newIdentDefs(rawSym, bindSym"duckdb_data_chunk")],
    body = mainBody,
    pragmas = nnkPragma.newTree(ident"cdecl")))

  # --- Build & register ---
  let pushdownVal = if isMultiCol: ident"true" else: ident"false"
  let regStmts = newStmtList()
  var tfArgs = newSeq[NimNode]()
  tfArgs.add(nnkExprEqExpr.newTree(ident"name", newLit nameStr))
  if namedParams:
    tfArgs.add(nnkExprEqExpr.newTree(ident"parameters",
      nnkPrefix.newTree(ident"@", nnkBracket.newTree())))
  else:
    var plist = nnkPrefix.newTree(ident"@", nnkBracket.newTree())
    for p in params:
      plist[1].add(newCall(bindSym"newLogicalType", p.kt))
    tfArgs.add(nnkExprEqExpr.newTree(ident"parameters", plist))
  tfArgs.add(nnkExprEqExpr.newTree(ident"projectionPushdown", pushdownVal))
  # Dispatched through the tableBind/tableInit/tableMain trampolines.
  tfArgs.add(nnkExprEqExpr.newTree(ident"bindProc", bindProcName))
  tfArgs.add(nnkExprEqExpr.newTree(ident"initProc", initProcName))
  tfArgs.add(nnkExprEqExpr.newTree(ident"mainProc", mainProcName))
  if localInitExpr != nil:
    tfArgs.add(nnkExprEqExpr.newTree(ident"initLocalProc", localInitExpr))

  regStmts.add(newLetStmt(tfName,
    newCall(bindSym"newTableFunction", tfArgs)))

  if namedParams:
    for p in params:
      regStmts.add(newCall(
        bindSym"duckdb_table_function_add_named_parameter",
        newDotExpr(tfName, ident"handle"),
        newDotExpr(newLit p.sym.strVal, ident"cstring"),
        newDotExpr(newCall(bindSym"newLogicalType", p.kt), ident"handle")))

  regStmts.add(newCall(bindSym"register", con, tfName))
  result.add(regStmts)

{.pop.}
