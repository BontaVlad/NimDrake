## In-memory `seq` table sources for `register`.
##
## `toSeqSource(values)` wraps a snapshot copy of a `seq[T]` (where `T` is an
## object) so it satisfies the `TableSource` concept used by
## `table_scan.register`: columns mirror the fields of `T`, and each scan gets
## a fresh cursor over the snapshot.
##
## Supported field types are scalars (`bool`, integers, floats, `string`,
## `seq[byte]`, `Int128`, `UInt128`), `Uuid`, temporal values (`DateTime`,
## `Timestamp`, `Time`, `ZonedTime`, `TimeInterval`), `DecimalType` (honoring
## a field's `duckDecimal(width, scale)` pragma), Nim enums, and `Option[T]`
## over any of those (NULL when `none`). Nested `seq`, objects, tuples and
## `Table` fields are rejected at compile time; use a custom `TableSource` or
## a table function for those.

import std/[macros, options, tables, times]
import nint128
import uuid4
import /[ffi, types, qresult, codec, ddl]
import /compatibility/decimal_compat

proc checkSeqField[F](name: static string) =
  ## Compile-time validation of a `register(seq)` field type; rejects nested
  ## collections/objects with a clear error.
  when F is Option:
    checkSeqField[typeof(default(F).get())](name)
  elif F is DecimalType or F is enum:
    discard
  elif F is seq[byte]:
    discard
  elif F is tuple or F is seq or F is Table or F is OrderedTable:
    {.error: "register(seq): field '" & name & "' has unsupported type " & $F &
      "; nested collections, objects and tuples are not supported. Use scalar, " &
      "Option[scalar], enum, DateTime/Timestamp/Time, DecimalType, Uuid, " &
      "Int128/UInt128, TimeInterval or seq[byte] fields, or a custom TableSource.".}
  else:
    const k = toDuckType(F)
    when k == DuckType.Invalid:
      {.error: "register(seq): field '" & name & "' has unsupported type " & $F &
        ". Use scalar, Option[scalar], enum, DateTime/Timestamp/Time, " &
        "DecimalType, Uuid, Int128/UInt128, TimeInterval or seq[byte] fields, " &
        "or a custom TableSource.".}

func seqFieldKind[T](): DuckType =
  when T is Option:
    seqFieldKind[typeof(default(T).get())]()
  elif T is DecimalType:
    DuckType.Decimal
  elif T is enum:
    DuckType.Enum
  elif T is seq[byte]:
    DuckType.Blob
  else:
    const k = toDuckType(T)
    when k == DuckType.Invalid:
      {.error: "register(seq): unsupported field type " & $T.}
    else:
      k

template seqFieldDuckType*(T: typedesc): static DuckType =
  ## The `DuckType` used to write a `register(seq)` field of type `T`.
  const k = seqFieldKind[T]()
  k

proc writeScalarValue[kt: static DuckType, F](
    w: var Vector[kt], row: int, val: F) {.inline.} =
  when kt == DuckType.Timestamp:
    when F is Timestamp:
      requireInitialized(DateTime(val),
        "register(seq): cannot scan an uninitialized Timestamp field value")
      w[row] = val
    elif F is DateTime:
      requireInitialized(val,
        "register(seq): cannot scan an uninitialized DateTime field value")
      w[row] = Timestamp(val)
    else:
      w[row] = val
  elif kt == DuckType.BigInt and F is int:
    w[row] = int64(val)
  elif kt == DuckType.UBigInt and F is uint:
    w[row] = uint64(val)
  elif kt == DuckType.Enum:
    w[row] = uint(ord(val) - ord(low(F)))
  else:
    w[row] = val

proc writeFieldValue[kt: static DuckType, F](
    w: var Vector[kt], row: int, val: F) {.inline.} =
  when F is Option:
    if val.isSome:
      writeScalarValue(w, row, val.get)
    else:
      w.setNull(row)
  else:
    writeScalarValue(w, row, val)

type
  SeqSource*[T: object] = ref object ## A snapshot-backed `TableSource` over a
    ## `seq[T]`. Create one with `toSeqSource`.
    data: seq[T]

proc validateSeqFieldValue[F](val: F) {.inline.} =
  ## Rejects an uninitialized `DateTime`/`Timestamp` field (or `some` of one)
  ## before it reaches a DuckDB scan callback.
  when F is Option:
    if val.isSome:
      validateSeqFieldValue(val.get)
  elif F is Timestamp:
    requireInitialized(DateTime(val),
      "register(seq): cannot scan an uninitialized Timestamp field value")
  elif F is DateTime:
    requireInitialized(val,
      "register(seq): cannot scan an uninitialized DateTime field value")

proc toSeqSource*[T: object](values: openArray[T]): SeqSource[T] =
  ## Copies `values` into a new `SeqSource` snapshot. Later changes to the
  ## original sequence are not visible to the registered view; call `register`
  ## again to refresh it. Raises `ValueError` when a row holds an uninitialized
  ## `DateTime`/`Timestamp` field value.
  var data = newSeq[T](values.len)
  for index, value in values:
    for name, field in fieldPairs(value):
      discard name
      validateSeqFieldValue(field)
    data[index] = value
  SeqSource[T](data: move data)

template isSeqObjectElement*(T: typedesc): bool =
  ## True when `T` is a plain user object type that `register` can scan as a
  ## table through a `SeqSource` (rather than a mapped scalar object such as
  ## `Option`, `DecimalType`, `Uuid`, or a `Table`).
  when T is object:
    when T is Option or T is DecimalType or T is Table or T is OrderedTable:
      false
    else:
      const k = toDuckType(T)
      k == DuckType.Invalid
  else:
    false

proc columns*[T: object](source: SeqSource[T]): seq[Column] =
  ## The row schema of `source`: one column per field of `T`, in declaration
  ## order. Field types follow `ddl.logicalTypeFor`, including a field's
  ## `duckDecimal(width, scale)` pragma. Raises `ValueError` for an object with
  ## no fields; unsupported field types fail at compile time.
  var probe: T
  var fieldCount = 0
  for name, field in fieldPairs(probe):
    checkSeqField[typeof(field)](name)
    inc fieldCount
  if fieldCount == 0:
    raise newException(ValueError,
      "register(seq): object type " & $T & " has no fields")
  let structLt = logicalTypeFor(T)
  var idx = 0
  for name, field in fieldPairs(probe):
    let childHandle = duckdb_struct_type_child_type(structLt.handle, idx.idx_t)
    result.add newColumn(name, newLogicalType(childHandle), idx)
    inc idx

proc cardinality*[T: object](source: SeqSource[T]): Cardinality =
  ## Exact row count of the snapshot.
  knownCardinality(source.data.len)

macro buildSeqFillFn(T: typedesc, source: typed, projectedIds: typed): untyped =
  var typeNode = getTypeInst(T)
  while typeNode.kind == nnkBracketExpr and typeNode.len == 2 and
      typeNode[0].kind == nnkSym and typeNode[0].strVal == "typeDesc":
    typeNode = typeNode[1]
  let td = typeNode.getImpl
  if td.kind != nnkTypeDef or td[2].kind != nnkObjectTy:
    error("register(seq): expected an object type, got " & repr(typeNode), T)

  var fields: seq[string]
  let recList = td[2][2]
  for f in recList:
    case f.kind
    of nnkIdentDefs:
      for k in 0 ..< f.len - 2:
        var nameNode = f[k]
        if nameNode.kind == nnkPragmaExpr:
          nameNode = nameNode[0]
        if nameNode.kind == nnkPostfix:
          nameNode = nameNode[1]
        if nameNode.kind notin {nnkIdent, nnkSym}:
          error("register(seq): unsupported field declaration", nameNode)
        fields.add nameNode.strVal
    of nnkRecCase, nnkRecWhen:
      error("register(seq): variant objects are not supported", f)
    else:
      error("register(seq): unsupported object field node " & $f.kind, f)
  if fields.len == 0:
    error("register(seq): object type has no fields", T)

  let srcSym = genSym(nskLet, "seqSrc")
  let projSym = genSym(nskLet, "seqProj")
  let cursorSym = genSym(nskVar, "seqCursor")
  let rowCountSym = ident"rowCount"
  let chunkSym = ident"chunk"

  let dataExpr = newDotExpr(srcSym, ident"data")
  let dataLen = newDotExpr(dataExpr, ident"len")
  let projLen = newDotExpr(projSym, ident"len")

  var body = newStmtList()
  # if cursor >= src.data.len: return 0
  body.add nnkIfStmt.newTree(
    nnkElifBranch.newTree(
      nnkInfix.newTree(ident">=", cursorSym, dataLen),
      newStmtList(nnkReturnStmt.newTree(newLit 0))))
  # let rowCount = min(src.data.len - cursor, VECTOR_SIZE)
  body.add newLetStmt(rowCountSym, newCall(ident"min",
    nnkInfix.newTree(ident"-", dataLen, cursorSym),
    bindSym"VECTOR_SIZE"))

  let caseStmt = nnkCaseStmt.newTree(ident"fieldIdx")
  var buf = newStmtList()
  for idx, fieldName in fields:
    let vecSym = genSym(nskLet, "vec")
    let wSym = genSym(nskVar, "w")
    let rSym = genSym(nskForVar, "r")
    let fieldAccessAt0 = newDotExpr(
      nnkBracketExpr.newTree(dataExpr, newLit 0), ident(fieldName))
    let ktExpr = newCall(bindSym"seqFieldDuckType",
      newCall(bindSym"typeof", fieldAccessAt0))
    let branch = newStmtList()
    branch.add newLetStmt(vecSym, newCall(
      bindSym"duckdb_data_chunk_get_vector", chunkSym,
      newCall(bindSym"idx_t", ident"outIdx")))
    branch.add newVarStmt(wSym, newCall(
      nnkBracketExpr.newTree(bindSym"initVector", ktExpr),
      vecSym, rowCountSym))
    let fieldAccess = newDotExpr(
      nnkBracketExpr.newTree(dataExpr, nnkInfix.newTree(ident"+",
        cursorSym, rSym)), ident(fieldName))
    branch.add nnkForStmt.newTree(rSym,
      nnkInfix.newTree(ident"..<", newLit 0, rowCountSym),
      newCall(bindSym"writeFieldValue", wSym, rSym, fieldAccess))
    caseStmt.add nnkOfBranch.newTree(newLit idx, branch)

  caseStmt.add nnkElse.newTree(newStmtList(
    nnkRaiseStmt.newTree(newCall(ident"newException", ident"ValueError",
      newLit("register(seq): invalid projected column index")))))

  buf.add newLetStmt(ident"fieldIdx",
    nnkBracketExpr.newTree(projSym, ident"outIdx"))
  buf.add caseStmt
  body.add nnkForStmt.newTree(ident"outIdx",
    nnkInfix.newTree(ident"..<", newLit 0, projLen), buf)
  body.add nnkAsgn.newTree(cursorSym,
    nnkInfix.newTree(ident"+", cursorSym, rowCountSym))
  body.add rowCountSym

  let lam = newProc(
    name = newEmptyNode(),
    params = @[bindSym"int",
      newIdentDefs(chunkSym, bindSym"duckdb_data_chunk")],
    body = body,
    procType = nnkLambda,
    pragmas = nnkPragma.newTree(ident"closure", ident"gcsafe"))

  result = quote do:
    block:
      var `cursorSym` = 0
      let `srcSym` = `source`
      let `projSym` = `projectedIds`
      `lam`

proc newProjectedFiller*[T: object](
    source: SeqSource[T], projectedIds: seq[int]): FillFn =
  ## Returns a fresh filler that writes only the source columns listed in
  ## `projectedIds` (output column `i` receives source column
  ## `projectedIds[i]`). Each returned filler keeps its own cursor starting at
  ## row 0, so repeated and concurrent scans are independent.
  buildSeqFillFn(T, source, projectedIds)

proc newFiller*[T: object](source: SeqSource[T]): FillFn =
  ## Returns a fresh filler over every column of `source`.
  var ids: seq[int]
  var probe: T
  for name, field in fieldPairs(probe):
    discard name
    discard field
    ids.add ids.len
  source.newProjectedFiller(ids)
