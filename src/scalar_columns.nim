## Column-at-a-time scalar UDFs — the vectorised tier of `registerScalar`.
##
## `conn.registerScalarColumns("name", myProc)` registers a Nim proc that is
## called once per DuckDB chunk with the input columns as typed `Vector[kt]`
## views and a `var Vector[outKt]` result to fill. The row count is `result.len`
## (or any input's `len`). This avoids the per-row wrapper overhead of
## `registerScalar`: one try block per chunk and validity-mask work done in
## whole `uint64` words.
##
##   proc triple(a: Vector[DuckType.BigInt],
##               result: var Vector[DuckType.BigInt]) =
##     for i in 0 ..< result.len:
##       result[i] = a[i] * 3
##   conn.registerScalarColumns("triple", triple)
##   conn.execute("SELECT triple(x) FROM t")
##
## Fixed-width inputs/outputs can be accessed through `rawData`, an
## `openArray` over the raw buffer for the C compiler to vectorise, e.g.
## `result.rawData[i] = a.rawData[i] * 3`. Text inputs are read zero-copy with
## `borrow` and written with `setString` from a caller buffer, without building
## a Nim `string` per row. NULL slots carry unspecified payloads; read them via
## `[]`/`valid` or guard with `valid(i)` when using `rawData`.
##
## NULL contract: by default, rows where ANY input cell is NULL are set NULL in
## the output by the wrapper after the call (ANDing input validity words into
## the output mask); the pass is skipped entirely when no input has a NULL.
## With `handlesNulls = true` validity is left to the proc (DuckDB special
## handling is enabled), so NULL inputs reach it as invalid cells and it must
## call `setNull`/`setValid` as needed.
##
## Exception contract: one try block per chunk catches `Exception` and reports
## it through `duckdb_scalar_function_set_error` (surfacing as `OperationError`
## at the caller). With `--panics:off` (the default) a `Defect` such as
## `IndexDefect` is reported as `<DefectName>: <msg>`.
import std/macros
import /[ffi, database, types, qresult, exceptions, scalar_functions]

proc propagateNulls(
    outVec: duckdb_vector,
    inputValidity: openArray[ptr UncheckedArray[uint64]],
    count: int) =
  ## ANDs every input validity word into the output validity so any row with a
  ## NULL input becomes NULL. Returns before touching the output when no input
  ## column has a NULL in this chunk.
  let words = (count + 63) shr 6
  if words == 0 or inputValidity.len == 0:
    return
  let rem = count and 63
  let tailBits = if rem == 0: high(uint64) else: (1'u64 shl rem) - 1
  var hasNull = false
  for val in inputValidity:
    if val != nil:
      for w in 0 ..< words:
        let bits = if w == words - 1: tailBits else: high(uint64)
        if (val[w] and bits) != bits:
          hasNull = true
          break
    if hasNull:
      break
  if not hasNull:
    return
  duckdb_vector_ensure_validity_writable(outVec)
  let outVal =
    cast[ptr UncheckedArray[uint64]](duckdb_vector_get_validity(outVec))
  for w in 0 ..< words:
    var mask = outVal[w]
    for val in inputValidity:
      if val != nil:
        mask = mask and val[w]
    outVal[w] = mask

proc unwrapVectorKt(n: NimNode, label: string): NimNode =
  ## Given a `Vector[kt]` type node, return the `kt` node.
  if n.kind != nnkBracketExpr or n.len != 2 or
      n[0].kind != nnkSym or n[0].strVal != "Vector":
    error("registerScalarColumns: " & label &
      " must be a Vector[kt]; got " & repr(n), n)
  let ktNode = n[1]
  if ktNode.kind in nnkIntLit .. nnkUInt64Lit: # an already evaluated enum value
    return newCall(bindSym"DuckType", newLit(ktNode.intVal.int))
  if ktNode.kind notin {nnkSym, nnkDotExpr, nnkIdent}:
    error("registerScalarColumns: " & label &
      " Vector kt must be a DuckType field; got " & repr(ktNode), n)
  ktNode

proc buildScalarColumns(con, f: NimNode, name: string,
                        handlesNulls: bool): NimNode =
  let procDef = f.getImpl
  if procDef.kind != nnkProcDef:
    error("registerScalarColumns expects a proc; got " & $procDef.kind, f)
  if procDef[2].kind != nnkEmpty:
    error("registerScalarColumns procs cannot be generic.", f)
  let fp = procDef[3]
  if fp[0].kind != nnkEmpty:
    error("registerScalarColumns: proc must return void and write into the " &
      "`var Vector` result parameter; got " & repr(fp[0]), f)

  var inputKts: seq[NimNode] = @[]
  var outKt: NimNode = nil
  for j in 1 ..< fp.len:
    let id = fp[j]
    if id[^1].kind != nnkEmpty:
      error("registerScalarColumns: parameters cannot have default values.", id)
    var ty = getTypeInst(id[^2])
    while ty.kind == nnkBracketExpr and ty.len == 2 and
        ty[0].kind == nnkSym and ty[0].strVal == "typeDesc":
      ty = ty[1]
    let isVar = ty.kind == nnkVarTy
    if isVar:
      ty = ty[0]
    let count = id.len - 2
    if isVar:
      if j != fp.len - 1 or count != 1 or outKt != nil:
        error("registerScalarColumns: the only `var Vector` parameter must " &
          "be a single result parameter at the end.", id)
      outKt = unwrapVectorKt(ty, "result parameter")
    else:
      if outKt != nil:
        error("registerScalarColumns: result vector parameter must be last.", id)
      let kt = unwrapVectorKt(ty, "input parameter")
      for _ in 0 ..< count:
        inputKts.add kt
  if outKt.isNil:
    error("registerScalarColumns: last parameter must be " &
      "`var Vector[outKt]` (the result vector).", f)

  let wrapperSym = genSym(nskProc, "scalarColumnsWrapper_" & name)
  let infoSym = ident"info"
  let rawSym = ident"rawChunk"
  let outSym = ident"output"
  let sizeSym = ident"size"
  let outVecSym = genSym(nskVar, "outVec")

  let body = newStmtList()
  body.add newCall(bindSym"registerForeignThread")
  body.add newLetStmt(sizeSym, newCall(bindSym"int",
    newCall(bindSym"duckdb_data_chunk_get_size", rawSym)))

  var inputIdents: seq[NimNode] = @[]
  var validityIdents: seq[NimNode] = @[]
  for j, kt in inputKts:
    let rawVecSym = genSym(nskLet, "rawVec" & $j)
    body.add newLetStmt(rawVecSym,
      newCall(bindSym"duckdb_data_chunk_get_vector", rawSym,
        newCall(bindSym"idx_t", newLit j)))
    let pSym = genSym(nskLet, "p" & $j)
    inputIdents.add pSym
    body.add newLetStmt(pSym,
      newCall(nnkBracketExpr.newTree(bindSym"initVector", kt),
        rawVecSym, sizeSym))
    let valSym = genSym(nskLet, "val" & $j)
    validityIdents.add valSym
    body.add newLetStmt(valSym,
      nnkCast.newTree(nnkPtrTy.newTree(nnkBracketExpr.newTree(
        bindSym"UncheckedArray", bindSym"uint64")),
        newCall(bindSym"duckdb_vector_get_validity", rawVecSym)))

  body.add newVarStmt(outVecSym,
    newCall(nnkBracketExpr.newTree(bindSym"initVector", outKt),
      outSym, sizeSym))

  let call = newCall(f)
  for p in inputIdents:
    call.add p
  call.add outVecSym
  let excBody = newStmtList(
    newCall(bindSym"duckdb_scalar_function_set_error", infoSym,
      newDotExpr(newCall(bindSym"callbackErrorMsg",
        newCall(bindSym"getCurrentException")), ident"cstring")),
    nnkReturnStmt.newTree(newEmptyNode()))
  body.add nnkTryStmt.newTree(
    newStmtList(call),
    nnkExceptBranch.newTree(bindSym"Exception", excBody))

  if not handlesNulls and inputKts.len > 0:
    let arrSym = genSym(nskLet, "inputValidity")
    var arrLit = nnkBracket.newTree()
    for v in validityIdents:
      arrLit.add v
    body.add newLetStmt(arrSym, arrLit)
    body.add newCall(bindSym"propagateNulls", outSym, arrSym, sizeSym)

  let wrapperProc = newProc(
    name = wrapperSym,
    params = @[
      newEmptyNode(),
      newIdentDefs(infoSym, bindSym"duckdb_function_info"),
      newIdentDefs(rawSym, bindSym"duckdb_data_chunk"),
      newIdentDefs(outSym, bindSym"duckdb_vector")],
    body = body,
    pragmas = nnkPragma.newTree(ident"cdecl"))

  let funSym = genSym(nskLet, "f_" & name)
  let handle = newDotExpr(funSym, ident"handle")
  let build = newStmtList(
    newLetStmt(funSym, newCall(bindSym"newScalarFunction", newLit name)),
    newCall(bindSym"duckdb_scalar_function_set_name", handle,
      newDotExpr(newLit name, ident"cstring")))
  for kt in inputKts:
    build.add newCall(bindSym"duckdb_scalar_function_add_parameter", handle,
      newDotExpr(newCall(bindSym"newLogicalType", kt), ident"handle"))
  build.add newCall(bindSym"duckdb_scalar_function_set_return_type", handle,
    newDotExpr(newCall(bindSym"newLogicalType", outKt), ident"handle"))
  build.add newCall(bindSym"duckdb_scalar_function_set_function", handle,
    wrapperSym)
  if handlesNulls:
    build.add newCall(bindSym"duckdb_scalar_function_set_special_handling",
      handle)
  build.add newCall(bindSym"register", con, funSym)

  result = newStmtList(wrapperProc, build)

macro registerScalarColumns*(con: typed, name: static string, f: typed,
                             handlesNulls: static bool = false): untyped =
  ## Register a chunk-at-a-time scalar UDF under the SQL name `name`.
  ##
  ## `f` is a proc whose parameters are input `Vector[kt]` views followed by a
  ## final `var Vector[outKt]` result; it returns void and runs once per chunk.
  ## The row count is `result.len`.
  ##
  ## Constants work as inputs (`f(x, 5)`): DuckDB passes a repeated vector of
  ## the right length. By default NULL inputs produce NULL outputs via a
  ## whole-word validity pass after `f`; `handlesNulls = true` enables special
  ## handling and leaves validity to `f`.
  if name.len == 0:
    error("registerScalarColumns: SQL function name cannot be empty", f)
  result = buildScalarColumns(con, f, name, handlesNulls)
