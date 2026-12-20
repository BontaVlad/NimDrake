## Register Nim procs as DuckDB **scalar UDFs** — SQL functions that run on
## one value at a time, e.g. `SELECT myfunc(col) FROM t`.
##
## `conn.registerScalar(myProc)` introspects the proc's parameter and return
## types at compile time, generates a `{.cdecl.}` DuckDB wrapper over the
## compile-time-typed `qresult` vector views, and registers it. The original
## proc stays a plain, unit-testable Nim proc.
##
## See the `registerScalar` macro for the full usage, NULL, and type contracts.
import std/[macros, strformat, options]
import /[ffi, database, types, qresult, exceptions]
import /tools/wrench

proc optionInnerType(t: NimNode): NimNode =
  ## Returns the inner `T` of an `Option[T]` type node; nil otherwise.
  if t.kind == nnkBracketExpr and t.len == 2:
    let head = t[0]
    let headSym = if head.kind == nnkSym: head
                  elif head.kind == nnkTypeOfExpr and head[0].kind == nnkSym: head[0]
                  else: nil
    if headSym != nil and headSym.strVal == "Option":
      return t[1]
  nil

proc unwrapTypeDesc(n: NimNode): NimNode =
  ## `getTypeInst` of a sym nested inside a generic bracket can resolve to
  ## `typeDesc[T]` instead of `T`; strip that wrapper.
  var t = getTypeInst(n)
  while t.kind == nnkBracketExpr and t.len == 2 and
      t[0].kind == nnkSym and t[0].strVal == "typeDesc":
    t = t[1]
  t

type
  ScalarFunctionBase* = object of RootObj ## Owns a DuckDB scalar-function
    ## handle; non-copyable.
    name*: string
    handle*: duckdb_scalar_function

  ScalarFunction* = ref object of ScalarFunctionBase ## Owns a DuckDB scalar
                                                    ## function handle.

proc `=destroy`(s: ScalarFunctionBase) =
  if s.handle != nil:
    duckdb_destroy_scalar_function(s.handle.addr)
  `=destroy`(s.name)

proc `=wasMoved`(s: var ScalarFunctionBase) =
  s.handle = nil
  s.name = ""

proc `=copy`(dest: var ScalarFunctionBase, source: ScalarFunctionBase) {.error.}
proc `=dup`(s: ScalarFunctionBase): ScalarFunctionBase {.error.}

proc newScalarFunction*(name: string): ScalarFunction =
  ## Creates an empty scalar function handle named `name`. Prefer
  ## `registerScalar`; this exists for hand-building a function with the
  ## raw DuckDB `duckdb_scalar_function_set_*` calls.
  result = ScalarFunction(name: name, handle: duckdb_create_scalar_function())

proc register*(con: Connection, fun: ScalarFunction) =
  ## Registers `fun` on `con` so SQL can call it. Raises `OperationError` on
  ## name collision or failure.
  check(
    duckdb_register_scalar_function(con.rawHandle, fun.handle),
    fmt"Failed to register function '{fun.name}'",
  )

proc registerScalarImpl(con: NimNode, nameStr: string, callable: NimNode,
                        formalParams: NimNode): NimNode =
  ## Shared code generator for the scalar UDF entry points. Builds the cdecl
  ## wrapper around `callable` (a proc symbol or lambda expression), creates
  ## the DuckDB scalar function named `nameStr`, and registers it on `con`.
  # return type
  if formalParams[0].kind == nnkEmpty:
    error("registerScalar proc must have a non-void return type.", formalParams[0])
  let retTypeNode = getTypeInst(formalParams[0])
  var retKt: NimNode
  var retIsOption = false
  block:
    let optInner = optionInnerType(retTypeNode)
    if not optInner.isNil:
      retIsOption = true
      if not optionInnerType(optInner).isNil:
        error("registerScalar: nested Option[Option[T]] return type is not supported.",
          formalParams[0])
      retKt = duckTypeDotExpr(unwrapTypeDesc(optInner))
      if retKt.isNil:
        error("registerScalar: unsupported Option return element type: " &
          repr(optInner), formalParams[0])
    else:
      retKt = duckTypeDotExpr(retTypeNode)
      if retKt.isNil:
        error("registerScalar: unsupported return type: " &
          repr(retTypeNode), formalParams[0])

  # params — collect (sym, type, kt) tuples, reject defaults
  type Param = tuple[sym: NimNode, ty: NimNode, kt: NimNode,
                     borrowed: bool, isOption: bool]
  var params: seq[Param]
  var hasOptionParam = false
  for j in 1 ..< formalParams.len:
    let id = formalParams[j]
    if id[^1].kind != nnkEmpty:
      error("registerScalar proc params cannot have default values.", id)
    let tyNode = getTypeInst(id[^2])
    let optInner = optionInnerType(tyNode)
    var ty: NimNode
    var kt: NimNode
    var borrowed: bool
    var isOption = false
    if not optInner.isNil:
      isOption = true
      hasOptionParam = true
      if not optionInnerType(optInner).isNil:
        error("registerScalar: nested Option[Option[T]] parameter is not supported.", id)
      let unwrapped = unwrapTypeDesc(optInner)
      ty = optInner
      kt = duckTypeDotExpr(unwrapped)
      if kt.isNil:
        error("registerScalar: unsupported Option parameter element type: " &
          repr(optInner), id)
      borrowed = repr(unwrapped) == "DuckStringRef"
    else:
      ty = tyNode
      kt = duckTypeDotExpr(tyNode)
      if kt.isNil:
        error("registerScalar: unsupported parameter type: " & repr(tyNode), id)
      borrowed = repr(tyNode) == "DuckStringRef"
    for k in 0 ..< id.len - 2:
      params.add((id[k], ty, kt, borrowed, isOption))

  # wrapper proc — gensymmed, cdecl, local
  let wrapperSym = genSym(nskProc, "scalarWrapper_" & nameStr)
  let infoSym  = ident"info"
  let rawSym   = ident"rawChunk"
  let outSym   = ident"output"
  let sizeSym  = ident"size"
  let iSym     = ident"i"

  # DuckDB entry point: runs on DuckDB worker threads (see registerForeignThread).
  let wrapperBody = newStmtList(newCall(bindSym"registerForeignThread"))

  # let size = int(duckdb_data_chunk_get_size(rawChunk))
  wrapperBody.add(newLetStmt(sizeSym,
    newCall(bindSym"int",
      newCall(bindSym"duckdb_data_chunk_get_size", rawSym))))

  # one let per input: let pJ = initVector[ktJ](
  #   duckdb_data_chunk_get_vector(rawChunk, idx_t(j)), size)
  var inputIdents: seq[NimNode]
  for j, p in params:
    let pSym = genSym(nskLet, "p" & $j)
    inputIdents.add(pSym)
    let getVec = newCall(bindSym"duckdb_data_chunk_get_vector",
      rawSym, newCall(bindSym"idx_t", newLit j))
    wrapperBody.add(newLetStmt(pSym,
      newCall(nnkBracketExpr.newTree(bindSym"initVector", p.kt),
        getVec, sizeSym)))

  # var outVec = initVector[retKt](output, size)
  let outVecSym = genSym(nskVar, "outVec")
  wrapperBody.add(newVarStmt(outVecSym,
    newCall(nnkBracketExpr.newTree(bindSym"initVector", retKt),
      outSym, sizeSym)))

  # per-row loop — if null then setNull else try-write
  let loopBody = newStmtList()

  # Plain (non-Option) params keep SQL null propagation: if any of them is
  # NULL the body is not called. With no Option params this covers every input,
  # exactly as before.
  var nullCheck: NimNode = nil
  for j, pSym in inputIdents:
    if hasOptionParam and params[j].isOption:
      continue
    let term = nnkPrefix.newTree(ident"not",
      newCall(newDotExpr(pSym, ident"valid"), iSym))
    if nullCheck.isNil:
      nullCheck = term
    else:
      nullCheck = nnkInfix.newTree(ident"or", nullCheck, term)

  # callArgs: p0[i], p1[i], … (or an Option binding per Option param)
  # Profiling hot path: an owning string argument decodes and allocates once
  # per valid row. DuckStringRef keeps this generated callback zero-copy; see
  # bench_callbacks/scalar_owning and scalar_borrowed.
  var callArgs: seq[NimNode]
  var optionLets: seq[NimNode]
  for j, pi in inputIdents:
    if params[j].isOption:
      let optSym = genSym(nskLet, "optArg" & $j)
      let valueExpr =
        if params[j].borrowed:
          newCall(newDotExpr(pi, ident"borrow"), iSym)
        else:
          nnkBracketExpr.newTree(pi, iSym)
      let someCall = newCall(
        nnkBracketExpr.newTree(bindSym"some", params[j].ty), valueExpr)
      let noneCall = newCall(
        nnkBracketExpr.newTree(bindSym"none", params[j].ty))
      optionLets.add(newLetStmt(optSym, nnkIfExpr.newTree(
        nnkElifExpr.newTree(
          newCall(newDotExpr(pi, ident"valid"), iSym), someCall),
        nnkElseExpr.newTree(noneCall))))
      callArgs.add(optSym)
    elif params[j].borrowed:
      callArgs.add(newCall(newDotExpr(pi, ident"borrow"), iSym))
    else:
      callArgs.add(nnkBracketExpr.newTree(pi, iSym))

  let tryBody = newStmtList()
  for stmt in optionLets:
    tryBody.add(stmt)
  if retIsOption:
    let resSym = genSym(nskLet, "res")
    tryBody.add(newLetStmt(resSym, newCall(callable, callArgs)))
    let writeSome = nnkAsgn.newTree(
      nnkBracketExpr.newTree(outVecSym, iSym),
      newCall(newDotExpr(resSym, bindSym"get")))
    let writeNull = newCall(newDotExpr(outVecSym, ident"setNull"), iSym)
    tryBody.add(nnkIfStmt.newTree(
      nnkElifBranch.newTree(
        newCall(newDotExpr(resSym, bindSym"isSome")),
        newStmtList(writeSome)),
      nnkElse.newTree(newStmtList(writeNull))))
  else:
    let write = nnkAsgn.newTree(
      nnkBracketExpr.newTree(outVecSym, iSym),
      newCall(callable, callArgs))
    tryBody.add(write)

  let excBody = newStmtList(
    newCall(bindSym"duckdb_scalar_function_set_error",
      infoSym,
      newDotExpr(      newCall(ident"getCurrentExceptionMsg"), ident"cstring")),
    nnkReturnStmt.newTree(newEmptyNode()))
  let exceptBranch = nnkExceptBranch.newTree(excBody)

  if nullCheck.isNil:
    # zero-arg or all-Option params — no plain null check, just try/write per row
    loopBody.add(nnkTryStmt.newTree(tryBody, exceptBranch))
  else:
    loopBody.add(nnkIfStmt.newTree(
      nnkElifBranch.newTree(nullCheck,
        newCall(newDotExpr(outVecSym, ident"setNull"), iSym)),
      nnkElse.newTree(
        newStmtList(nnkTryStmt.newTree(tryBody, exceptBranch)))))

  wrapperBody.add(nnkForStmt.newTree(
    iSym, nnkInfix.newTree(ident"..<", newLit 0, sizeSym), loopBody))

  # assemble the wrapper proc
  let wrapperParams = @[
    newEmptyNode(),
    newIdentDefs(infoSym, bindSym"duckdb_function_info"),
    newIdentDefs(rawSym,  bindSym"duckdb_data_chunk"),
    newIdentDefs(outSym, bindSym"duckdb_vector")]
  let wrapperProc = newProc(
    name = wrapperSym,
    params = wrapperParams,
    body = wrapperBody,
    pragmas = nnkPragma.newTree(ident"cdecl"))

  # build + register block (runs at call site)
  let fSym = genSym(nskLet, "f_" & nameStr)
  let buildStmts = newStmtList(
    newLetStmt(fSym,
      newCall(bindSym"newScalarFunction", newLit nameStr)),
    newCall(bindSym"duckdb_scalar_function_set_name",
      newDotExpr(fSym, ident"handle"),
      newDotExpr(newLit nameStr, ident"cstring")))

  for p in params:
    buildStmts.add(
      newCall(bindSym"duckdb_scalar_function_add_parameter",
        newDotExpr(fSym, ident"handle"),
        newDotExpr(newCall(bindSym"newLogicalType", p.kt), ident"handle")))

  buildStmts.add(
    newCall(bindSym"duckdb_scalar_function_set_return_type",
      newDotExpr(fSym, ident"handle"),
      newDotExpr(newCall(bindSym"newLogicalType", retKt), ident"handle")))
  buildStmts.add(
    newCall(bindSym"duckdb_scalar_function_set_function",
      newDotExpr(fSym, ident"handle"), wrapperSym))
  if hasOptionParam:
    # Pass NULL cells through to the wrapper; Option params bind none(T) and
    # plain params are still checked for NULL per row.
    buildStmts.add(
      newCall(bindSym"duckdb_scalar_function_set_special_handling",
        newDotExpr(fSym, ident"handle")))
  buildStmts.add(
    newCall(bindSym"register", con, fSym))

  result = newStmtList(wrapperProc, buildStmts)

macro registerScalar*(con: typed, procSym: typed): untyped =
  ## Register a Nim proc as a DuckDB scalar UDF under the proc's own name.
  ##
  ## Usage:
  ##   proc doubleValue(a, b: int64): int64 = a * b
  ##   conn.registerScalar(doubleValue)
  ##   conn.execute("SELECT doubleValue(i, i) FROM range(3) t(i)")
  ##
  ## The user proc is a normal, callable, unit-testable Nim proc. The macro
  ## introspects its param/return types, emits a `{.cdecl.}` DuckDB wrapper
  ## bound to compile-time-dispatched `Vector[kt]` views, builds the
  ## `ScalarFunction`, and registers it against `con`.
  ##
  ## NULL contract: by default, SQL null-propagating. If ANY input cell is NULL
  ## the body is NOT called and the output cell is NULL. To handle NULLs
  ## yourself, use `Option[T]` parameters and/or an `Option[T]` return type:
  ##
  ## - An `Option[T]` parameter receives `none(T)` for a NULL cell and
  ##   `some(value)` otherwise. When at least one parameter is `Option[T]`,
  ##   DuckDB special handling is enabled so NULLs reach the wrapper. Plain
  ##   (non-Option) parameters still propagate: if one of them is NULL the body
  ##   is not called and the output is NULL.
  ## - An `Option[T]` return type writes NULL when the proc returns `none`, and
  ##   the unwrapped value when it returns `some(v)`.
  ##
  ## Example:
  ##   import std/options
  ##   proc coalesceLabel(s: Option[string]): string =
  ##     if s.isSome: s.get else: "missing"
  ##   proc safeDiv(a, b: int64): Option[float64] =
  ##     if b == 0: none(float64) else: some(a.float64 / b.float64)
  ##
  ## Type contract: param/return types must be supported by `duckTypeDotExpr`
  ## (bool, ints, uints, floats, string, ``seq[byte]``, Timestamp/DateTime, Time,
  ## TimeInterval, Int128, UInt128, Uuid). `Option[T]` wraps the same scalar
  ## types; nested `Option` and unsupported element types are rejected at
  ## compile time. Decimal/Enum/complex kinds are rejected at compile time.
  ## Zero-param procs are allowed (constant function).
  ##
  ## Exception contract: if the body raises, the wrapper calls
  ## `duckdb_scalar_function_set_error` with `currentExceptionMsg()` and aborts.
  let procDef = procSym.getImpl
  if procDef.kind != nnkProcDef:
    error("registerScalar expects a proc; got " & $procDef.kind, procSym)
  if procDef[2].kind != nnkEmpty:        # generic params
    error("registerScalar procs cannot be generic.", procSym)
  result = registerScalarImpl(con, procSym.strVal, procSym, procDef[3])

macro registerScalar*(con: typed, name: static string, callable: typed): untyped =
  ## Register a Nim proc or lambda as a DuckDB scalar UDF under the SQL name
  ## `name`.
  ##
  ##   conn.registerScalar("tax", proc(x: float64): float64 = x * 1.2)
  ##   conn.registerScalar("tax", priceWithTax)   # proc symbol, renamed
  ##
  ## `callable` is either a proc symbol (registered under `name` instead of the
  ## proc's own name) or a non-capturing lambda expression with explicit
  ## parameter and return types. Parameter/return type rules, NULL handling and
  ## the `Option[T]` contract are identical to `registerScalar(con, procSym)`;
  ## the lambda is called directly from the DuckDB callback, so it cannot
  ## capture enclosing local variables.
  var formalParams: NimNode
  case callable.kind
  of nnkSym:
    let procDef = callable.getImpl
    if procDef.kind != nnkProcDef:
      error("registerScalar expects a proc symbol or lambda; got " &
        $procDef.kind, callable)
    if procDef[2].kind != nnkEmpty:
      error("registerScalar procs cannot be generic.", callable)
    formalParams = procDef[3]
  of nnkLambda:
    if callable[2].kind != nnkEmpty:
      error("registerScalar lambdas cannot be generic.", callable)
    formalParams = callable[3]
  else:
    error("registerScalar expects a proc symbol or lambda; got " &
      $callable.kind, callable)
  if name.len == 0:
    error("registerScalar: SQL function name cannot be empty", callable)
  result = registerScalarImpl(con, name, callable, formalParams)
