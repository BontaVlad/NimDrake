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
import /[ffi, database, types, qresult, exceptions, ddl, struct_mapping]
import /nested
import /compatibility/decimal_compat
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

  ScalarFunctionSet* = object ## Owns a DuckDB scalar-function set handle.
    name*: string
    handle*: duckdb_scalar_function_set

proc `=destroy`(s: ScalarFunctionBase) =
  if s.handle != nil:
    duckdb_destroy_scalar_function(s.handle.addr)
  `=destroy`(s.name)

proc `=wasMoved`(s: var ScalarFunctionBase) =
  s.handle = nil
  s.name = ""

proc `=copy`(dest: var ScalarFunctionBase, source: ScalarFunctionBase) {.error.}
proc `=dup`(s: ScalarFunctionBase): ScalarFunctionBase {.error.}

proc `=destroy`(s: ScalarFunctionSet) =
  if s.handle != nil:
    duckdb_destroy_scalar_function_set(s.handle.addr)
  `=destroy`(s.name)

proc `=wasMoved`(s: var ScalarFunctionSet) =
  s.handle = nil
  s.name = ""

proc `=copy`(dest: var ScalarFunctionSet, source: ScalarFunctionSet) {.error.}
proc `=dup`(s: ScalarFunctionSet): ScalarFunctionSet {.error.}

proc newScalarFunction*(name: string): ScalarFunction =
  ## Creates an empty scalar function handle named `name`. Prefer
  ## `registerScalar`; this exists for hand-building a function with the
  ## raw DuckDB `duckdb_scalar_function_set_*` calls.
  result = ScalarFunction(name: name, handle: duckdb_create_scalar_function())

proc newScalarFunctionSet*(name: string): ScalarFunctionSet =
  ## Creates an empty scalar-function overload set named `name`. Prefer
  ## `registerScalarOverloads`.
  ScalarFunctionSet(name: name, handle: duckdb_create_scalar_function_set(name.cstring))

proc register*(con: Connection, fun: ScalarFunction) =
  ## Registers `fun` on `con` so SQL can call it. Raises `OperationError` on
  ## name collision or failure.
  check(
    duckdb_register_scalar_function(con.rawHandle, fun.handle),
    fmt"Failed to register function '{fun.name}'",
  )

proc addOverload*(set: ScalarFunctionSet, fun: ScalarFunction) =
  ## Adds `fun` as an overload of `set`. Raises `OperationError` on failure.
  check(
    duckdb_add_scalar_function_to_set(set.handle, fun.handle),
    fmt"Failed to add overload to function set '{set.name}'",
  )

proc register*(con: Connection, set: ScalarFunctionSet) =
  ## Registers the overload `set` on `con`. Raises `OperationError` on name
  ## collision or failure.
  check(
    duckdb_register_scalar_function_set(con.rawHandle, set.handle),
    fmt"Failed to register function set '{set.name}'",
  )

# ---------------------------------------------------------------------------
# Runtime helpers used by generated wrappers
# ---------------------------------------------------------------------------

type
  ScalarArg[T] = object
    ## Wraps a complex argument so the generic row decoder sees one Option cell.
    value: Option[T]

  TempVector = object
    ## Owns a one-row vector and the selection vector that picks its row.
    vec: duckdb_vector
    sel: duckdb_selection_vector

  ComplexWriter = object
    ## Copies `duckdb_value`s through a temp vector into rows of the output
    ## vector; owns the temp vector and the output logical type.
    ltype: LogicalType
    tmp: TempVector

proc argValid[T](a: ScalarArg[T]): bool {.inline.} = a.value.isSome
proc argGet[T](a: ScalarArg[T]): T {.inline.} = a.value.get
proc argOption[T](a: ScalarArg[T]): Option[T] {.inline.} = a.value

proc decodeScalarArgs[T](raw: duckdb_data_chunk, col: int): seq[ScalarArg[T]] =
  ## Decodes chunk column `col` through the generic object row decoder, using a
  ## synthetic schema whose only named field is `value`.
  let vec = duckdb_data_chunk_get_vector(raw, col.idx_t)
  let lt = newLogicalType(duckdb_vector_get_column_type(vec))
  var cols = newSeq[Column](col + 1)
  for k in 0 ..< col:
    cols[k] = newColumn("arg" & $k, lt, k)
  cols[col] = newColumn("value", lt, col)
  toSeqInto(wrapDataChunk(raw, newChunkMeta(cols)), result)

proc scalarLogicalType[T](width, scale: static int): LogicalType =
  ## Logical type for enum/DecimalType/complex `T`, honoring explicit decimal
  ## precision at the top level and in LIST elements. Unsupported types raise
  ## `logicalTypeFor`'s compile-time error naming the type.
  when T is DecimalType:
    newLogicalType(duckdb_create_decimal_type(uint8(width), uint8(scale)))
  elif T is Option:
    type Inner = typeof(default(T).get())
    scalarLogicalType[Inner](width, scale)
  elif T is seq[byte]:
    logicalTypeFor[T](T)
  elif T is seq:
    type Element = typeof(default(T)[0])
    newLogicalType(duckdb_create_list_type(
      scalarLogicalType[Element](width, scale).handle))
  else:
    logicalTypeFor[T](T)

proc enumToRaw[T: enum](v: T): uint {.inline.} =
  uint(enumPosition(v))

proc rawToEnum[T: enum](raw: uint): T {.inline.} =
  enumAt[T](int(raw))

proc `=destroy`(t: TempVector) =
  if t.sel != nil:
    duckdb_destroy_selection_vector(t.sel)
  if t.vec != nil:
    duckdb_destroy_vector(addr t.vec)

proc initComplexWriter(output: duckdb_vector): ComplexWriter =
  result.ltype = newLogicalType(duckdb_vector_get_column_type(output))
  result.tmp.vec = duckdb_create_vector(result.ltype.handle, 1)
  result.tmp.sel = duckdb_create_selection_vector(1)
  duckdb_selection_vector_get_data_ptr(result.tmp.sel)[] = 0

proc setOutputNull(output: duckdb_vector, row: int) {.inline.} =
  duckdb_vector_ensure_validity_writable(output)
  let validity = cast[ptr uint64](duckdb_vector_get_validity(output))
  duckdb_validity_set_row_invalid(validity, row.idx_t)

proc writeComplex[T](w: var ComplexWriter, output: duckdb_vector, row: int,
                     value: T) =
  var dv = toDuckValue(toNimValue(value), w.ltype)
  defer: duckdb_destroy_value(addr dv)
  duckdb_vector_reference_value(w.tmp.vec, dv)
  duckdb_vector_copy_sel(w.tmp.vec, output, w.tmp.sel, 1, 0, row.idx_t)

proc readVarargs[kt: static DuckType, T](
    raw: duckdb_data_chunk, firstCol, row, size: int,
    dst: var seq[T]): bool =
  ## Refills `dst` with argument columns `firstCol..<columnCount` for `row`.
  ## Returns false when any argument is NULL, propagating NULL to the result.
  dst.setLen 0
  result = true
  let columns = duckdb_data_chunk_get_column_count(raw).int
  for col in firstCol ..< columns:
    let v = initVector[kt](
      duckdb_data_chunk_get_vector(raw, col.idx_t), size)
    if v.valid(row):
      when T is enum:
        dst.add(rawToEnum[T](v[row]))
      elif T is DecimalType:
        dst.add(v[row])
      elif T is DuckStringRef:
        dst.add(v.borrow(row))
      else:
        when T is int: dst.add(int(v[row]))
        elif T is uint: dst.add(uint(v[row]))
        else: dst.add(v[row])
    else:
      result = false

# ---------------------------------------------------------------------------
# Macro code generation
# ---------------------------------------------------------------------------

type
  ParamKind = enum pkScalar, pkEnum, pkDecimal, pkComplex

  Param = tuple[ty, unwrapped, kt: NimNode, kind: ParamKind,
               borrowed, isOption: bool]

  BuiltScalar = object
    wrapperProc: NimNode
    config: seq[NimNode]
    fSym: NimNode

proc classifyType(t: NimNode): ParamKind =
  if repr(t) == "DecimalType":
    return pkDecimal
  if repr(t) == "DuckStringRef": # an object, but holds a VARCHAR
    return pkScalar
  let impl = getTypeImpl(t)
  case impl.kind
  of nnkEnumTy:
    pkEnum
  of nnkObjectTy:
    if impl[2].len == 0: pkScalar else: pkComplex
  of nnkTupleTy, nnkTupleConstr:
    if impl.len == 0: pkScalar else: pkComplex
  of nnkBracketExpr:
    if impl.len == 2 and impl[0].repr == "seq":
      let elem = impl[1].repr
      if elem == "byte" or elem == "uint8": pkScalar else: pkComplex
    else:
      pkScalar
  else:
    pkScalar

proc varargsElement(t: NimNode): NimNode =
  if t.kind == nnkBracketExpr and t.len == 2 and
      t[0].repr in ["openArray", "varargs"]:
    return t[1]
  nil

proc kindKt(kind: ParamKind, unwrapped: NimNode): NimNode =
  case kind
  of pkScalar: duckTypeDotExpr(unwrapped)
  of pkDecimal: newDotExpr(ident"DuckType", ident"Decimal")
  of pkEnum: newDotExpr(ident"DuckType", ident"Enum")
  of pkComplex: nil

proc logicalTypeExpr(kind: ParamKind, kt, ty: NimNode,
                     width, scale: int): NimNode =
  if kind == pkScalar:
    newCall(bindSym"newLogicalType", kt)
  else:
    newCall(nnkBracketExpr.newTree(bindSym"scalarLogicalType", ty),
      newLit width, newLit scale)

proc buildScalarFunction(nameStr: string, callable: NimNode,
                         formalParams: NimNode, width, scale: int): BuiltScalar =
  # return type
  if formalParams[0].kind == nnkEmpty:
    error("registerScalar proc must have a non-void return type.", formalParams[0])
  let retTypeNode = getTypeInst(formalParams[0])
  var retIsOption = false
  var retUnwrapped: NimNode
  let retOptInner = optionInnerType(retTypeNode)
  if not retOptInner.isNil:
    retIsOption = true
    if not optionInnerType(retOptInner).isNil:
      error("registerScalar: nested Option[Option[T]] return type is not supported.",
        formalParams[0])
    retUnwrapped = unwrapTypeDesc(retOptInner)
  else:
    retUnwrapped = retTypeNode
  let retKind = classifyType(retUnwrapped)
  let retKt = kindKt(retKind, retUnwrapped)

  # params — collect (type, kt, kind) tuples, reject defaults
  var params: seq[Param]
  var hasOptionParam = false
  var hasVararg = false
  var varTy: NimNode
  var varUnwrapped: NimNode
  var varKt: NimNode
  var varKind: ParamKind
  var varTemplate = ""
  for j in 1 ..< formalParams.len:
    let id = formalParams[j]
    if id[^1].kind != nnkEmpty:
      error("registerScalar proc params cannot have default values.", id)
    let tyNode = getTypeInst(id[^2])
    let elem = varargsElement(tyNode)
    if not elem.isNil:
      varTemplate = repr(tyNode)
      if j != formalParams.len - 1:
        error("registerScalar: openArray/varargs parameter must be last: " &
          varTemplate, id)
      if not optionInnerType(elem).isNil:
        error("registerScalar: Option elements are not supported in " &
          varTemplate, id)
      varUnwrapped = unwrapTypeDesc(elem)
      varKind = classifyType(varUnwrapped)
      if varKind == pkComplex:
        error("registerScalar: unsupported varargs element type: " &
          repr(elem), id)
      varKt = kindKt(varKind, varUnwrapped)
      varTy = elem
      hasVararg = true
      continue
    let optInner = optionInnerType(tyNode)
    var ty: NimNode
    var unwrapped: NimNode
    var borrowed: bool
    var isOption = false
    if not optInner.isNil:
      isOption = true
      hasOptionParam = true
      if not optionInnerType(optInner).isNil:
        error("registerScalar: nested Option[Option[T]] parameter is not supported.", id)
      ty = optInner
      unwrapped = unwrapTypeDesc(optInner)
      borrowed = repr(unwrapped) == "DuckStringRef"
    else:
      ty = tyNode
      unwrapped = tyNode
      borrowed = repr(tyNode) == "DuckStringRef"
    let kind = classifyType(unwrapped)
    let kt = kindKt(kind, unwrapped)
    for k in 0 ..< id.len - 2:
      params.add((ty, unwrapped, kt, kind, borrowed, isOption))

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

  # one binding per fixed input: scalar vector or decoded complex rows
  var inputIdents: seq[NimNode]
  for j, p in params:
    let pSym = genSym(nskLet, "p" & $j)
    inputIdents.add(pSym)
    if p.kind == pkComplex:
      wrapperBody.add(newLetStmt(pSym,
        newCall(nnkBracketExpr.newTree(bindSym"decodeScalarArgs", p.unwrapped),
          rawSym, newLit j)))
    else:
      let getVec = newCall(bindSym"duckdb_data_chunk_get_vector",
        rawSym, newCall(bindSym"idx_t", newLit j))
      wrapperBody.add(newLetStmt(pSym,
        newCall(nnkBracketExpr.newTree(bindSym"initVector", p.kt),
          getVec, sizeSym)))

  var vaSym: NimNode
  if hasVararg:
    vaSym = genSym(nskVar, "va")
    wrapperBody.add(newVarStmt(vaSym,
      newCall(nnkBracketExpr.newTree(bindSym"newSeq", varTy), newLit 0)))

  # var outVec = initVector[retKt](output, size), or a complex writer
  var outVecSym: NimNode
  var writerSym: NimNode
  if retKind == pkComplex:
    writerSym = genSym(nskVar, "cw")
    wrapperBody.add(newVarStmt(writerSym,
      newCall(bindSym"initComplexWriter", outSym)))
  else:
    outVecSym = genSym(nskVar, "outVec")
    wrapperBody.add(newVarStmt(outVecSym,
      newCall(nnkBracketExpr.newTree(bindSym"initVector", retKt),
        outSym, sizeSym)))

  proc nullResultStmt(): NimNode =
    if retKind == pkComplex:
      newCall(bindSym"setOutputNull", outSym, iSym)
    else:
      newCall(newDotExpr(outVecSym, ident"setNull"), iSym)

  # per-row loop — if null then setNull else try-write
  let loopBody = newStmtList()

  # Plain (non-Option) params keep SQL null propagation: if any of them is
  # NULL the body is not called. With no Option params this covers every input,
  # exactly as before.
  var nullCheck: NimNode = nil
  for j, pSym in inputIdents:
    if hasOptionParam and params[j].isOption:
      continue
    var term: NimNode
    if params[j].kind == pkComplex:
      term = nnkPrefix.newTree(ident"not",
        newCall(bindSym"argValid", nnkBracketExpr.newTree(pSym, iSym)))
    else:
      term = nnkPrefix.newTree(ident"not",
        newCall(newDotExpr(pSym, ident"valid"), iSym))
    if nullCheck.isNil:
      nullCheck = term
    else:
      nullCheck = nnkInfix.newTree(ident"or", nullCheck, term)
  if hasVararg:
    let term = nnkPrefix.newTree(ident"not",
      newCall(nnkBracketExpr.newTree(bindSym"readVarargs", varKt, varUnwrapped),
        rawSym, newLit params.len, iSym, sizeSym, vaSym))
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
    let p = params[j]
    let idx = nnkBracketExpr.newTree(pi, iSym)
    if p.isOption:
      if p.kind == pkComplex:
        callArgs.add(newCall(bindSym"argOption", idx))
      else:
        let optSym = genSym(nskLet, "optArg" & $j)
        var valueExpr: NimNode
        if p.kind == pkEnum:
          valueExpr = newCall(nnkBracketExpr.newTree(bindSym"rawToEnum", p.unwrapped), idx)
        elif p.borrowed:
          valueExpr = newCall(newDotExpr(pi, ident"borrow"), iSym)
        else:
          valueExpr = vectorArg(p.unwrapped, idx)
        let someCall = newCall(
          nnkBracketExpr.newTree(bindSym"some", p.ty), valueExpr)
        let noneCall = newCall(
          nnkBracketExpr.newTree(bindSym"none", p.ty))
        optionLets.add(newLetStmt(optSym, nnkIfExpr.newTree(
          nnkElifExpr.newTree(
            newCall(newDotExpr(pi, ident"valid"), iSym), someCall),
          nnkElseExpr.newTree(noneCall))))
        callArgs.add(optSym)
    elif p.kind == pkComplex:
      callArgs.add(newCall(bindSym"argGet", idx))
    elif p.kind == pkEnum:
      callArgs.add(newCall(nnkBracketExpr.newTree(bindSym"rawToEnum", p.unwrapped), idx))
    elif p.borrowed:
      callArgs.add(newCall(newDotExpr(pi, ident"borrow"), iSym))
    else:
      # Plain params are in the NULL-skip check above and every vector has
      # length `size`, so the read needs neither a bounds check nor the NULL
      # select.
      callArgs.add(vectorArg(p.unwrapped,
        newCall(bindSym"readValidUnchecked", pi, iSym)))
  if hasVararg:
    callArgs.add(vaSym)

  proc enumRawExpr(inner: NimNode): NimNode =
    newCall(nnkBracketExpr.newTree(bindSym"enumToRaw", retUnwrapped), inner)

  let tryBody = newStmtList()
  for stmt in optionLets:
    tryBody.add(stmt)
  if retKind == pkComplex:
    let resSym = genSym(nskLet, "res")
    tryBody.add(newLetStmt(resSym, newCall(callable, callArgs)))
    if retIsOption:
      let writeSome = newCall(bindSym"writeComplex", writerSym, outSym, iSym,
        newCall(newDotExpr(resSym, bindSym"get")))
      let writeNull = newCall(bindSym"setOutputNull", outSym, iSym)
      tryBody.add(nnkIfStmt.newTree(
        nnkElifBranch.newTree(
          newCall(newDotExpr(resSym, bindSym"isSome")),
          newStmtList(writeSome)),
        nnkElse.newTree(newStmtList(writeNull))))
    else:
      tryBody.add(newCall(bindSym"writeComplex", writerSym, outSym, iSym, resSym))
  elif retKind == pkEnum:
    let resSym = genSym(nskLet, "res")
    if retIsOption:
      tryBody.add(newLetStmt(resSym, newCall(callable, callArgs)))
      let writeSome = nnkAsgn.newTree(
        nnkBracketExpr.newTree(outVecSym, iSym),
        enumRawExpr(newCall(newDotExpr(resSym, bindSym"get"))))
      let writeNull = newCall(newDotExpr(outVecSym, ident"setNull"), iSym)
      tryBody.add(nnkIfStmt.newTree(
        nnkElifBranch.newTree(
          newCall(newDotExpr(resSym, bindSym"isSome")),
          newStmtList(writeSome)),
        nnkElse.newTree(newStmtList(writeNull))))
    else:
      tryBody.add(nnkAsgn.newTree(
        nnkBracketExpr.newTree(outVecSym, iSym),
        enumRawExpr(newCall(callable, callArgs))))
  elif retIsOption:
    let resSym = genSym(nskLet, "res")
    tryBody.add(newLetStmt(resSym, newCall(callable, callArgs)))
    let writeSome = newCall(bindSym"storeUnchecked", outVecSym, iSym,
      newCall(newDotExpr(resSym, bindSym"get")))
    let writeNull = newCall(newDotExpr(outVecSym, ident"setNull"), iSym)
    tryBody.add(nnkIfStmt.newTree(
      nnkElifBranch.newTree(
        newCall(newDotExpr(resSym, bindSym"isSome")),
        newStmtList(writeSome)),
      nnkElse.newTree(newStmtList(writeNull))))
  else:
    # `i < size` and `outVec` has length `size`: no bounds check (P23).
    tryBody.add(newCall(bindSym"storeUnchecked", outVecSym, iSym,
      newCall(callable, callArgs)))

  let excBody = newStmtList(
    newCall(bindSym"duckdb_scalar_function_set_error",
      infoSym,
      newDotExpr(newCall(bindSym"callbackErrorMsg",
        newCall(bindSym"getCurrentException")), ident"cstring")),
    nnkReturnStmt.newTree(newEmptyNode()))
  let exceptBranch = nnkExceptBranch.newTree(bindSym"Exception", excBody)

  if nullCheck.isNil:
    # zero-arg or all-Option params — no plain null check, just try/write per row
    loopBody.add(nnkTryStmt.newTree(tryBody, exceptBranch))
  else:
    loopBody.add(nnkIfStmt.newTree(
      nnkElifBranch.newTree(nullCheck,
        newStmtList(nullResultStmt())),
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
  result.wrapperProc = newProc(
    name = wrapperSym,
    params = wrapperParams,
    body = wrapperBody,
    pragmas = nnkPragma.newTree(ident"cdecl"))

  # build + configure the scalar function (registration is left to the caller)
  let fSym = genSym(nskLet, "f_" & nameStr)
  result.fSym = fSym
  result.config.add(newLetStmt(fSym,
    newCall(bindSym"newScalarFunction", newLit nameStr)))
  result.config.add(newCall(bindSym"duckdb_scalar_function_set_name",
    newDotExpr(fSym, ident"handle"),
    newDotExpr(newLit nameStr, ident"cstring")))

  for p in params:
    let ltExpr = logicalTypeExpr(p.kind, p.kt, p.unwrapped, width, scale)
    result.config.add(
      newCall(bindSym"duckdb_scalar_function_add_parameter",
        newDotExpr(fSym, ident"handle"),
        newDotExpr(ltExpr, ident"handle")))

  if hasVararg:
    let ltExpr = logicalTypeExpr(varKind, varKt, varUnwrapped, width, scale)
    result.config.add(
      newCall(bindSym"duckdb_scalar_function_set_varargs",
        newDotExpr(fSym, ident"handle"),
        newDotExpr(ltExpr, ident"handle")))

  result.config.add(
    newCall(bindSym"duckdb_scalar_function_set_return_type",
      newDotExpr(fSym, ident"handle"),
      newDotExpr(
        logicalTypeExpr(retKind, retKt, retUnwrapped, width, scale),
        ident"handle")))
  result.config.add(
    newCall(bindSym"duckdb_scalar_function_set_function",
      newDotExpr(fSym, ident"handle"), wrapperSym))
  if hasOptionParam:
    # Pass NULL cells through to the wrapper; Option params bind none(T) and
    # plain params are still checked for NULL per row.
    result.config.add(
      newCall(bindSym"duckdb_scalar_function_set_special_handling",
        newDotExpr(fSym, ident"handle")))

proc extractCallable(callable: NimNode): NimNode =
  ## Returns the formal-params node for a proc symbol or lambda; reports the
  ## same compile errors for unsupported callables.
  case callable.kind
  of nnkSym:
    let procDef = callable.getImpl
    if procDef.kind != nnkProcDef:
      error("registerScalar expects a proc symbol or lambda; got " &
        $procDef.kind, callable)
    if procDef[2].kind != nnkEmpty:
      error("registerScalar procs cannot be generic.", callable)
    procDef[3]
  of nnkLambda:
    if callable[2].kind != nnkEmpty:
      error("registerScalar lambdas cannot be generic.", callable)
    callable[3]
  else:
    error("registerScalar expects a proc symbol or lambda; got " &
      $callable.kind, callable)

macro registerScalar*(con: typed, procSym: typed,
                      decimalWidth: static int = 18,
                      decimalScale: static int = 3): untyped =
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
  ## Overloads: registering several procedures under one SQL name (with
  ## different parameter counts or types) is done with `registerScalarOverloads`;
  ## DuckDB then picks the overload from the argument types/count.
  ##
  ## Varargs: a LAST parameter `openArray[T]` (or `varargs[T]`) maps to
  ## `duckdb_scalar_function_set_varargs`; SQL callers may pass zero or more
  ## `T` arguments, which arrive as one reused `seq[T]`. `Option` elements,
  ## complex elements and non-last varargs fail at compile time. A NULL in any
  ## vararg cell propagates NULL to the result, like fixed arguments.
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
  ##   ```nim
  ##   import std/options
  ##   proc coalesceLabel(s: Option[string]): string =
  ##     if s.isSome: s.get else: "missing"
  ##   proc safeDiv(a, b: int64): Option[float64] =
  ##     if b == 0: none(float64) else: some(a.float64 / b.float64)
  ##   ```
  ##
  ## Type contract: scalar params/returns are the types supported by
  ## `duckTypeDotExpr` (bool, ints, uints, floats, string, ``seq[byte]``,
  ## Timestamp/DateTime, Time, TimeInterval, Int128, UInt128, Uuid). Enums,
  ## `DecimalType`, `seq[T]` (LIST), objects and tuples (STRUCT) are also
  ## supported, directly or wrapped in `Option[T]`. Decimal precision for a
  ## top-level `DecimalType` (or `seq[DecimalType]`) comes from
  ## `decimalWidth`/`decimalScale` (default 18/3); STRUCT fields use the
  ## `duckDecimal` pragma or the 18/3 default. Complex values decode/encode
  ## through `struct_mapping` and `complex`. Nested `Option` and unsupported
  ## element types are rejected at compile time, naming the type. Zero-param
  ## procs are allowed (constant function).
  ##
  ## Exception contract: if the body raises, the wrapper calls
  ## `duckdb_scalar_function_set_error` (surfacing as `OperationError`) and
  ## aborts the query. A `Defect` is reported as `<DefectName>: <msg>` when
  ## built with `--panics:off` (the default); `--panics:on` still aborts the
  ## process.
  let procDef = procSym.getImpl
  if procDef.kind != nnkProcDef:
    error("registerScalar expects a proc; got " & $procDef.kind, procSym)
  if procDef[2].kind != nnkEmpty:        # generic params
    error("registerScalar procs cannot be generic.", procSym)
  let built = buildScalarFunction(procSym.strVal, procSym, procDef[3],
    decimalWidth, decimalScale)
  result = newStmtList(built.wrapperProc)
  for stmt in built.config:
    result.add(stmt)
  result.add(newCall(bindSym"register", con, built.fSym))

macro registerScalar*(con: typed, name: static string, callable: typed,
                      decimalWidth: static int = 18,
                      decimalScale: static int = 3): untyped =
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
  if name.len == 0:
    error("registerScalar: SQL function name cannot be empty", callable)
  let formalParams = extractCallable(callable)
  let built = buildScalarFunction(name, callable, formalParams,
    decimalWidth, decimalScale)
  result = newStmtList(built.wrapperProc)
  for stmt in built.config:
    result.add(stmt)
  result.add(newCall(bindSym"register", con, built.fSym))

macro registerScalarOverloads*(con: typed, name: static string,
                               overloads: varargs[typed]): untyped =
  ## Register several Nim procs/lambdas as overloads of one SQL function name.
  ##
  ##   conn.registerScalarOverloads("describe",
  ##     proc(x: int64): string = "int",
  ##     proc(x: string): string = "string")
  ##   conn.execute("SELECT describe(1), describe('a')")
  ##
  ## Builds one DuckDB scalar function per overload, adds them to a scalar
  ## function set and registers the set once, so DuckDB dispatches by argument
  ## type and count. Each overload follows the same type, NULL and exception
  ## contracts as `registerScalar` (default decimal precision 18/3).
  if name.len == 0:
    error("registerScalarOverloads: SQL function name cannot be empty", con)
  if overloads.len == 0:
    error("registerScalarOverloads expects at least one proc or lambda.", con)
  let setSym = genSym(nskLet, "fset")
  result = newStmtList(newLetStmt(setSym,
    newCall(bindSym"newScalarFunctionSet", newLit name)))
  for ov in overloads:
    let formalParams = extractCallable(ov)
    let built = buildScalarFunction(name, ov, formalParams, 18, 3)
    result.add(built.wrapperProc)
    for stmt in built.config:
      result.add(stmt)
    result.add(newCall(bindSym"addOverload", setSym, built.fSym))
  result.add(newCall(bindSym"register", con, setSym))
