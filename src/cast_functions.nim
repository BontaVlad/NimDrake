## Register Nim procs as DuckDB **cast functions** — custom conversions between
## two DuckDB logical types, invoked by `CAST(x AS T)`, `TRY_CAST` and, when
## registered with a non-negative implicit cost, implicit casts (e.g. INSERT
## coercion).
##
## `conn.registerCast(source, target, f, implicitCost = -1)` takes the source
## and target `LogicalType`s (plain, alias or enum types) and a Nim closure
## `proc(x: A): B` over the scalar types `scalar_functions` supports. NULL input
## is written as NULL without calling `f`. An exception raised by `f` (defects
## included) fails `CAST` with its message; in `TRY_CAST` mode the row is set to
## NULL through `duckdb_cast_function_set_row_error` and the cast continues.
##
## Enum logical types are handled through their dictionary: `uint` passes the
## raw entry index, `string` passes the label.
import /[ffi, database, types, qresult, exceptions]

template scalarKind(T: typedesc): DuckType =
  const kt = toDuckType(T)
  when kt == DuckType.Invalid or kt == DuckType.Decimal or kt in DuckComplexKind:
    {.error: "registerCast: unsupported scalar type".}
  else:
    kt

type
  CastBox[A, B] = ref object of RootObj
    f: proc(x: A): B {.closure.}
    srcIsEnum, tgtIsEnum: bool
    srcLabels, tgtLabels: seq[string]

proc labelIndex(labels: seq[string], label: string): int =
  for i, l in labels:
    if l == label:
      return i
  -1

proc dictionaryLabels(t: LogicalType): seq[string] =
  ## Labels of an enum type, read from DuckDB so that types obtained from the
  ## catalog or a result work as well as ones built in Nim.
  for i in 0'u32 ..< duckdb_enum_dictionary_size(t.handle):
    let label = duckdb_enum_dictionary_value(t.handle, i.idx_t)
    result.add($label)
    duckdb_free(cast[pointer](label))

proc destroyCastBox(p: pointer) {.cdecl.} =
  registerForeignThread()
  if p != nil:
    GC_unref(cast[ref RootObj](p))

proc castRun[sk, tk: static DuckType, A, B](
    info: duckdb_function_info, count: idx_t,
    input, output: duckdb_vector,
    box: CastBox[A, B]): bool =
  let n = int(count)
  let inp = initVector[sk](input, n)
  var outV = initVector[tk](output, n)
  let tryMode = duckdb_cast_function_get_cast_mode(info) == DUCKDB_CAST_TRY
  for i in 0 ..< n:
    if not inp.valid(i):
      outV.setNull(i)
      continue
    try:
      var x: A
      when sk == DuckType.Enum:
        let idx = int(inp[i])
        when A is string:
          if idx < 0 or idx >= box.srcLabels.len:
            raise newException(ValueError, "enum index out of range")
          x = box.srcLabels[idx]
        else:
          x = A(idx)
      else:
        x = A(inp[i])
      let y = box.f(x)
      when tk == DuckType.Enum:
        when B is string:
          let labelIdx = labelIndex(box.tgtLabels, y)
          if labelIdx < 0:
            raise newException(ValueError, "enum type has no label: " & y)
          outV[i] = uint(labelIdx)
        else:
          if y >= uint(box.tgtLabels.len):
            raise newException(ValueError, "enum index out of range: " & $y)
          outV[i] = uint(y)
      else:
        outV[i] = nimOf(tk)(y)
    except Exception as e:
      let msg = callbackErrorMsg(e)
      if tryMode:
        duckdb_cast_function_set_row_error(info, msg.cstring, i.idx_t, output)
      else:
        duckdb_cast_function_set_error(info, msg.cstring)
        return false
  true

proc castCallback[A, B](info: duckdb_function_info, count: idx_t,
                        input, output: duckdb_vector): bool {.cdecl.} =
  registerForeignThread()
  # `cursor`: borrow, no refcount. DuckDB calls this from several worker
  # threads at once; a counted copy did a non-atomic incRef/decRef (and
  # `rememberCycle`) on the shared box per call and crashed.
  let box {.cursor.} = cast[CastBox[A, B]](duckdb_cast_function_get_extra_info(info))
  const srcKt = scalarKind(A)
  const tgtKt = scalarKind(B)
  template go[sk, tk: static DuckType]() =
    return castRun[sk, tk, A, B](info, count, input, output, box)
  when A is uint or A is string:
    when B is uint or B is string:
      if box.srcIsEnum:
        if box.tgtIsEnum: go[DuckType.Enum, DuckType.Enum]()
        else: go[DuckType.Enum, tgtKt]()
      else:
        if box.tgtIsEnum: go[srcKt, DuckType.Enum]()
        else: go[srcKt, tgtKt]()
    else:
      if box.srcIsEnum: go[DuckType.Enum, tgtKt]()
      else: go[srcKt, tgtKt]()
  else:
    when B is uint or B is string:
      if box.tgtIsEnum: go[srcKt, DuckType.Enum]()
      else: go[srcKt, tgtKt]()
    else:
      go[srcKt, tgtKt]()

proc registerCast*[A, B](con: Connection, source, target: LogicalType,
                         f: proc(x: A): B {.closure.},
                         implicitCost: int64 = -1) =
  ## Registers `f` as a DuckDB cast from `source` to `target` on `con`.
  ## `implicitCost < 0` makes the cast explicit only (`CAST`/`TRY_CAST`);
  ## a non-negative cost also allows implicit casts, lower costs winning.
  ## Raises `OperationError` if the logical types do not match `A` and `B`.
  const srcKt = scalarKind(A)
  const tgtKt = scalarKind(B)
  let srcKind = toDuckType(source)
  let tgtKind = toDuckType(target)
  var srcIsEnum = false
  when A is uint or A is string:
    srcIsEnum = srcKind == DuckType.Enum
  if not srcIsEnum and srcKind != srcKt:
    raise newException(OperationError,
      "registerCast: source type " & $srcKind & " does not match parameter type")
  var tgtIsEnum = false
  when B is uint or B is string:
    tgtIsEnum = tgtKind == DuckType.Enum
  if not tgtIsEnum and tgtKind != tgtKt:
    raise newException(OperationError,
      "registerCast: target type " & $tgtKind & " does not match return type")
  var srcLabels, tgtLabels: seq[string]
  if srcIsEnum: srcLabels = dictionaryLabels(source)
  if tgtIsEnum: tgtLabels = dictionaryLabels(target)
  let box = CastBox[A, B](f: f, srcIsEnum: srcIsEnum, tgtIsEnum: tgtIsEnum,
                          srcLabels: srcLabels, tgtLabels: tgtLabels)
  GC_ref(box)
  var handle = duckdb_create_cast_function()
  duckdb_cast_function_set_source_type(handle, source.handle)
  duckdb_cast_function_set_target_type(handle, target.handle)
  duckdb_cast_function_set_implicit_cast_cost(handle, implicitCost)
  duckdb_cast_function_set_function(handle, castCallback[A, B])
  duckdb_cast_function_set_extra_info(handle, cast[pointer](box), destroyCastBox)
  let state = duckdb_register_cast_function(con.rawHandle, handle)
  duckdb_destroy_cast_function(handle.addr)
  check(state, "Failed to register cast function")
