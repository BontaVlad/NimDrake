## Mapping between Nim objects and DuckDB rows and STRUCT values.
##
## Column names are matched case-insensitively. A field's `sqlName` pragma
## replaces the field name for the lookup, at the top level and
## inside nested STRUCTs. Extra columns are ignored, missing optional fields
## become `none`, and missing required fields raise `ValueError`. When *no*
## field name matches any column and the result has exactly one STRUCT column,
## that column is decoded as the object itself (e.g. `SELECT data FROM t` into
## the struct's own type). Decoded values own their storage.
##
## Rows can also be decoded into tuples (anonymous or named). A tuple is
## matched positionally to the result columns: the column count must equal the
## tuple's arity (otherwise `ValueError`), and each element decodes like an
## object field.
##
## Fields may be scalar types (including `DecimalType`, which accepts any
## `DECIMAL(w, s)` column), `Option[T]` (NULL or a missing column becomes
## `none`), nested objects matched against a STRUCT, `seq[T]` matched
## against a LIST, `Table[K, V]` and `OrderedTable[K, V]` matched against a
## MAP (scalar keys and values, including `DecimalType`; `OrderedTable` keeps
## the entry order), and Nim enums matched against a DuckDB ENUM.
##
## Decoding is planned once per chunk: `rowPlan` resolves every field of the
## target object against the chunk schema, binds all column and STRUCT-child
## views up front, translates ENUM dictionaries into Nim ordinals, and binds
## LIST views. The per-row pass then performs no FFI calls. Materialize with
## `toSeq` / `toSeqInto`, or iterate lazily with `rows`. DDL generation and
## named-type creation live in the `ddl` module.

import std/[options, strutils, tables, times, typetraits]

import ./qresult
import ./codec
import ./stats
import ./types
import ./field_pragmas
import ./compatibility/decimal_compat

template unwrapped[T](_: typedesc[Option[T]]): typedesc[T] = T
  ## The value type inside an `Option[T]`.

template mapKeyType[K, V](_: typedesc[Table[K, V]]): typedesc = K
template mapValueType[K, V](_: typedesc[Table[K, V]]): typedesc = V
template mapKeyType[K, V](_: typedesc[OrderedTable[K, V]]): typedesc = K
template mapValueType[K, V](_: typedesc[OrderedTable[K, V]]): typedesc = V

proc findField(names: openArray[string], wanted, context: string): int =
  ## Exact-match lookup with a case-insensitive fallback; raises `ValueError`
  ## when several columns match equally well.
  result = -1
  for index, name in names:
    if name == wanted:
      if result >= 0:
        raise newException(ValueError,
          "ambiguous field '" & wanted & "' in " & context)
      result = index
  if result >= 0:
    return

  for index, name in names:
    if cmpIgnoreCase(name, wanted) == 0:
      if result >= 0:
        raise newException(ValueError,
          "ambiguous case-insensitive field '" & wanted & "' in " &
          context)
      result = index

func fieldKind(T: typedesc): DuckType =
  ## The DuckDB kind used to validate and decode a mapped field. A
  ## `DecimalType` field reads any `DECIMAL(w, s)` column; writing a decimal
  ## still needs explicit width/scale, so the global `toDuckType` stays
  ## strict.
  when T is DecimalType:
    DuckType.Decimal
  else:
    toDuckType(T)

proc requireKind(view: ColumnView, expected: DuckType, valueType: string) =
  if view.kind != expected:
    raise newException(ValueError,
      "cannot decode " & $view.kind & " as " & valueType)

# ---------------------------------------------------------------------------
# Chunk decode plan
#
# A `DecodePlan` lays out one plan node per decodable field node of the
# target type, depth-first in field order. `slotsFor`, `collect`, and
# `decodeAt` walk the identical structure, so slot numbers computed during
# planning line up with the ones consumed while decoding a row.
# ---------------------------------------------------------------------------

func slotsFor[T](_: typedesc[T]): int =
  ## Number of plan nodes (bound views) that decoding a value of type `T`
  ## occupies: one per scalar/list/struct node, plus the nodes of every
  ## contained field.
  when T is Option:
    1 + slotsFor(unwrapped(T))
  elif T is seq:
    1
  elif T is Table or T is OrderedTable:
    1
  elif T is tuple:
    var value: T
    result = 1
    for _, field in fieldPairs(value):
      result += slotsFor(typeof(field))
  elif T is object:
    const kind = fieldKind(T)
    when kind == DuckType.Invalid:
      var value: T
      result = 1
      for _, field in fieldPairs(value):
        result += slotsFor(typeof(field))
    else:
      1
  else:
    1

type
  ListViewBox[kt: static DuckType] = ref object of RootObj
    ## Type-erased holder for a chunk-bound `ListView`, stored in
    ## `DecodePlan.lists` and cast back by `decodeAt` for `seq` fields.
    view: ListView[kt]

  MapBox[ktKey, ktVal: static DuckType] = ref object of RootObj
    ## Type-erased holder for a chunk-bound `MapView`, stored in
    ## `DecodePlan.maps` and cast back by `decodeAt` for `Table` fields.
    view: MapView[ktKey, ktVal]

  DecodePlan = object
    ## All per-chunk state needed to decode rows without further FFI calls.
    ##
    ## `slots` holds one bound `ColumnView` per node. `enumBySlot` maps an
    ## ENUM node's slot to a dictionary-index -> Nim-ordinal table. `lists`
    ## holds chunk-bound `ListView`s for `seq` nodes. `missing` records the
    ## slots of optional nodes whose source column/field is absent.
    slots: seq[ColumnView]
    enumBySlot: seq[seq[int32]]
    lists: seq[RootRef]
    maps: seq[RootRef]
    missing: seq[int]
    hasMissing: bool
    rootStruct: bool ## True when the whole object is decoded from a single
                     ## STRUCT column (slot 0 is the root node).

proc storeValidated[T](view: ColumnView, plan: var DecodePlan,
                       slot: int): int =
  ## Validates `view` against the canonical DuckDB kind of `T`, stores it,
  ## and returns the next slot. Compile-time error for unmapped types.
  const kind = fieldKind(T)
  when kind == DuckType.Invalid:
    {.error: "unsupported struct mapping field type " & $T.}
  view.requireKind(kind, $T)
  plan.slots[slot] = view
  slot + 1

proc collect[T](view: ColumnView, plan: var DecodePlan, slot: int,
                context: string): int
  ## Resolves node `slot` (and recursively its children) for target type `T`
  ## against `view`, storing bound views and enum tables into `plan`.
  ## Returns the next unconsumed slot. Raises `ValueError` for kind
  ## mismatches and missing non-optional fields.

proc collectTupleChildren[T: tuple](structView: ColumnView,
                                    plan: var DecodePlan, slot: int): int =
  ## Plans the positional children of a STRUCT node decoded into tuple `T`.
  let bound = structView.bindAs(DuckType.Struct)
  var expected = 0
  var probe: T
  for _, _ in fieldPairs(probe):
    inc expected
  if bound.structChildCount != expected:
    raise newException(ValueError,
      "tuple arity mismatch: expected " & $expected & ", got " &
      $bound.structChildCount)
  result = slot + 1
  var index = 0
  for _, field in fieldPairs(probe):
    result = collect[typeof(field)](
      bound.structChild(index), plan, result, "tuple " & $T)
    inc index

proc collectObjectChildren[T: object](structView: ColumnView,
                                      plan: var DecodePlan, slot: int,
                                      context: string): int =
  ## Plans the children of a STRUCT node decoded into object `T`; children
  ## are matched to STRUCT members by (case-insensitive) field name, using a
  ## field's `sqlName` pragma when present.
  if structView.ltype.childNames == nil:
    raise newException(ValueError, "STRUCT field names are unavailable")
  let names = structView.ltype.childNames[]
  let fieldColumns = fieldColumnNames(T)
  result = slot + 1
  let bound = structView.bindAs(DuckType.Struct)
  var probe: T
  var fieldIndex = 0
  for _, field in fieldPairs(probe):
    let wanted = fieldColumns[fieldIndex]
    inc fieldIndex
    let index = findField(names, wanted, context)
    if index >= 0:
      result = collect[typeof(field)](
        bound.structChild(index), plan, result, context)
    elif field is Option:
      plan.hasMissing = true
      plan.missing.add(result)
      inc result, slotsFor(typeof(field))
    else:
      raise newException(ValueError,
        "missing non-optional STRUCT field '" & wanted & "'")

proc collect[T](view: ColumnView, plan: var DecodePlan, slot: int,
                context: string): int =
  when T is Option:
    plan.slots[slot] = view
    collect[unwrapped(T)](view, plan, slot + 1, context)
  elif T is seq[byte]:
    storeValidated[T](view, plan, slot)
  elif T is seq:
    view.requireKind(DuckType.List, $T)
    plan.slots[slot] = view
    type Element = typeof(default(T)[0])
    plan.lists[slot] = ListViewBox[fieldKind(Element)](
      view: initListView[fieldKind(Element)](view))
    slot + 1
  elif T is Table or T is OrderedTable:
    type Key = mapKeyType(T)
    type Value = mapValueType(T)
    const keyKind = fieldKind(Key)
    const valueKind = fieldKind(Value)
    when keyKind == DuckType.Invalid or valueKind == DuckType.Invalid:
      {.error: "unsupported MAP key/value type in struct mapping: " & $T.}
    elif keyKind in DuckComplexKind or valueKind in DuckComplexKind:
      {.error: "MAP key/value must be scalar in struct mapping: " & $T.}
    else:
      view.requireKind(DuckType.Map, $T)
      plan.slots[slot] = view
      plan.maps[slot] = MapBox[keyKind, valueKind](
        view: initMapView[keyKind, valueKind](view))
    slot + 1
  elif T is enum:
    view.requireKind(DuckType.Enum, $T)
    if view.ltype.enumLabels == nil:
      raise newException(ValueError, "ENUM labels are unavailable for " & $T)
    let labels = view.ltype.enumLabels[]
    var table = newSeq[int32](labels.len)
    for index, label in labels:
      block found:
        for value in enumValues[T]():
          if $value == label:
            table[index] = enumPosition(value).int32
            break found
        raise newException(ValueError,
          "DuckDB ENUM label '" & label & "' is not present in " & $T)
    plan.slots[slot] = view
    plan.enumBySlot[slot] = table
    slot + 1
  elif T is ZonedTime:
    case view.kind
    of DuckType.TimeTz, DuckType.TimestampTz, DuckType.TimestampTzNs:
      plan.slots[slot] = view
      slot + 1
    else:
      raise newException(ValueError,
        "cannot decode " & $view.kind & " as ZonedTime")
  elif T is DateTime:
    case view.kind
    of DuckType.Timestamp, DuckType.Date, DuckType.TimestampS,
        DuckType.TimestampMs, DuckType.TimestampNs:
      plan.slots[slot] = view
      slot + 1
    else:
      raise newException(ValueError,
        "cannot decode " & $view.kind & " as DateTime")
  elif T is tuple:
    view.requireKind(DuckType.Struct, $T)
    plan.slots[slot] = view
    collectTupleChildren[T](view, plan, slot)
  elif T is object:
    const kind = fieldKind(T)
    when kind == DuckType.Invalid:
      view.requireKind(DuckType.Struct, $T)
      plan.slots[slot] = view
      collectObjectChildren[T](view, plan, slot, "STRUCT " & $T)
    else:
      storeValidated[T](view, plan, slot)
  else:
    storeValidated[T](view, plan, slot)

proc newPlan(total: int): DecodePlan =
  result.slots = newSeq[ColumnView](total)
  result.enumBySlot = newSeq[seq[int32]](total)
  result.lists = newSeq[RootRef](total)
  result.maps = newSeq[RootRef](total)

proc rowPlan*[T: object | tuple](chunk: DataChunk): DecodePlan =
  ## Resolves every field of object `T` against `chunk.meta` and binds all
  ## needed views once for the whole chunk. Raises `ValueError` if a
  ## non-optional field has no matching column.
  ##
  ## Object fields match columns by name (case-insensitively), using the
  ## field's `sqlName` pragma when present. If no field name matches any
  ## column and the chunk has exactly one STRUCT column, the whole object is
  ## decoded from that column instead.
  ##
  ## Tuple targets are matched positionally to the result columns: the column
  ## count must equal the tuple's arity, otherwise `ValueError` is raised.
  when T is tuple:
    var probe: T
    var arity = 0
    for _, _ in fieldPairs(probe):
      inc arity
    if chunk.meta.columns.len != arity:
      raise newException(ValueError,
        "tuple arity mismatch: expected " & $arity & " columns, got " &
        $chunk.meta.columns.len)
    var total = 0
    for _, field in fieldPairs(probe):
      inc total, slotsFor(typeof(field))
    result = newPlan(total)
    var slot = 0
    var column = 0
    for _, field in fieldPairs(probe):
      slot = collect[typeof(field)](
        chunk.vector(column), result, slot, "tuple " & $T)
      inc column
    doAssert slot == total
  else:
    let fieldColumns = fieldColumnNames(T)
    var names = newSeq[string](chunk.meta.columns.len)
    for index, column in chunk.meta.columns:
      names[index] = column.name

    block chooseStrategy:
      var probe: T
      var fieldIndex = 0
      for _, _ in fieldPairs(probe):
        if findField(names, fieldColumns[fieldIndex], "query result") >= 0:
          break chooseStrategy
        inc fieldIndex
      if chunk.meta.columns.len == 1 and
          chunk.meta.columns[0].kind == DuckType.Struct:
        result = newPlan(slotsFor(T))
        result.rootStruct = true
        discard collect[T](chunk.vector(0), result, 0, "query result")
        return

    var probe: T
    var total = 0
    for _, field in fieldPairs(probe):
      inc total, slotsFor(typeof(field))
    result = newPlan(total)

    var slot = 0
    var fieldIndex = 0
    for _, field in fieldPairs(probe):
      let wanted = fieldColumns[fieldIndex]
      inc fieldIndex
      let index = findField(names, wanted, "query result")
      if index >= 0:
        slot = collect[typeof(field)](
          chunk.vector(index), result, slot, "query result")
      elif field is Option:
        result.hasMissing = true
        result.missing.add(slot)
        inc slot, slotsFor(typeof(field))
      else:
        raise newException(ValueError,
          "missing non-optional column '" & wanted & "' for " & $T)
    doAssert slot == total

# ---------------------------------------------------------------------------
# Row decoding
# ---------------------------------------------------------------------------

proc decodeScalar[T](destination: var T, view: ptr ColumnView, row: int)
    {.inline.} =
  const kind = fieldKind(T)
  when kind == DuckType.Invalid:
    {.error: "unsupported struct mapping field type " & $T.}
  else:
    # readCell reads through a non-owning view: no per-cell DataChunk
    # reference copy (and so no reference counting) for every row and field.
    when kind in DuckComplexKind:
      destination = view[].bindAs(kind)[row]
    elif T is int:
      destination = int(view[].readCell(kind, row))
    elif T is uint:
      destination = uint(view[].readCell(kind, row))
    else:
      destination = view[].readCell(kind, row)

proc requireCell[T](plan: DecodePlan, slot, row: int): ptr ColumnView
    {.inline.} =
  ## The bound view for node `slot`, borrowed from the plan (not copied: a
  ## copy would count references to its chunk and logical type per cell);
  ## raises `ValueError` when the cell is NULL (never called for `Option`
  ## nodes, which accept NULL).
  if not plan.slots[slot].valid(row):
    raise newException(ValueError,
      "NULL in non-optional field of type " & $T)
  addr plan.slots[slot]

proc convertMapScalar[T](raw: sink nimOf(fieldKind(T))): T {.inline.} =
  ## Converts a map key/value read from a `MapView` into the Nim field type
  ## `T` (handling `int`/`uint`/`DateTime` narrowing/widening aliases). Takes
  ## the raw cell as `sink` so string/seq payloads move instead of copying.
  when T is int:
    int(raw)
  elif T is uint:
    uint(raw)
  elif T is DateTime:
    DateTime(raw)
  else:
    raw

proc decodeAt[T](destination: var T, plan: DecodePlan, slot: int,
                 row: int): int {.inline.}
  ## Decodes the node at `slot` for `row` into `destination` and returns the
  ## next slot. Mirrors `collect` exactly.

proc decodeAt[T](destination: var T, plan: DecodePlan, slot: int,
                 row: int): int {.inline.} =
  when T is Option:
    type Value = unwrapped(T)
    let absent = plan.hasMissing and slot in plan.missing
    if absent or not plan.slots[slot].valid(row):
      destination = none(Value)
      result = slot + 1 + slotsFor(Value)
    else:
      var value: Value
      result = decodeAt[Value](value, plan, slot + 1, row)
      destination = some(value)
  elif T is seq[byte]:
    decodeScalar(destination, requireCell[T](plan, slot, row), row)
    result = slot + 1
  elif T is seq:
    type Element = typeof(default(T)[0])
    discard requireCell[T](plan, slot, row)
    let lv = addr cast[ListViewBox[fieldKind(Element)]](plan.lists[slot]).view
    destination = borrowList(lv, row).toSeq
    result = slot + 1
  elif T is Table or T is OrderedTable:
    discard requireCell[T](plan, slot, row)
    type Key = mapKeyType(T)
    type Value = mapValueType(T)
    const keyKind = fieldKind(Key)
    const valueKind = fieldKind(Value)
    let mv = addr cast[MapBox[keyKind, valueKind]](plan.maps[slot]).view
    let count = mapRowLen(mv, row)
    when T is OrderedTable:
      destination = initOrderedTable[Key, Value](count)
    else:
      destination = initTable[Key, Value](count)
    eachMapEntry(mv, row, key, value):
      destination[convertMapScalar[Key](key)] =
        convertMapScalar[Value](value)
    result = slot + 1
  elif T is enum:
    let view = requireCell[T](plan, slot, row)
    let raw = view[].readCell(DuckType.Enum, row).int
    let table = plan.enumBySlot[slot]
    if raw < 0 or raw >= table.len:
      raise newException(ValueError, "ENUM index is outside its schema")
    destination = enumAt[T](table[raw].int)
    result = slot + 1
  elif T is ZonedTime:
    let view = requireCell[T](plan, slot, row)
    case view[].kind
    of DuckType.TimeTz:
      destination = view[].readCell(DuckType.TimeTz, row)
    of DuckType.TimestampTz:
      destination = view[].readCell(DuckType.TimestampTz, row)
    of DuckType.TimestampTzNs:
      destination = view[].readCell(DuckType.TimestampTzNs, row)
    else:
      raise newException(ValueError,
        "cannot decode " & $view[].kind & " as ZonedTime")
    result = slot + 1
  elif T is DateTime:
    let view = requireCell[T](plan, slot, row)
    case view[].kind
    of DuckType.Timestamp:
      destination = DateTime(view[].readCell(DuckType.Timestamp, row))
    of DuckType.Date:
      destination = view[].readCell(DuckType.Date, row)
    of DuckType.TimestampS:
      destination = view[].readCell(DuckType.TimestampS, row)
    of DuckType.TimestampMs:
      destination = view[].readCell(DuckType.TimestampMs, row)
    of DuckType.TimestampNs:
      destination = view[].readCell(DuckType.TimestampNs, row)
    else:
      raise newException(ValueError,
        "cannot decode " & $view[].kind & " as DateTime")
    result = slot + 1
  elif T is tuple:
    discard requireCell[T](plan, slot, row)
    result = slot + 1
    for _, field in fieldPairs(destination):
      result = decodeAt[typeof(field)](field, plan, result, row)
  elif T is object:
    const kind = fieldKind(T)
    when kind == DuckType.Invalid:
      discard requireCell[T](plan, slot, row)
      result = slot + 1
      for _, field in fieldPairs(destination):
        result = decodeAt[typeof(field)](field, plan, result, row)
    else:
      decodeScalar(destination, requireCell[T](plan, slot, row), row)
      result = slot + 1
  else:
    decodeScalar(destination, requireCell[T](plan, slot, row), row)
    result = slot + 1

proc decodeRowInto[T](destination: var T, plan: DecodePlan,
                      row: int) {.inline.}

proc decodeRow[T](plan: DecodePlan, row: int): T {.inline.}

template scalarField(F: typedesc): bool =
  ## Whether a field of type `F` decodes as one scalar cell (the
  ## `decodeScalar` branch of `decodeAt`).
  not (F is Option) and not (F is Table) and not (F is OrderedTable) and
    not (F is enum) and not (F is ZonedTime) and not (F is DateTime) and
    not (F is tuple) and (F isnot seq or F is seq[byte]) and
    (F isnot object or fieldKind(F) != DuckType.Invalid)

template columnValue(F: typedesc): bool =
  ## Whether values of type `F` can be decoded a column at a time.
  scalarField(F) or F is enum or F is DateTime

proc columnField[F](): bool {.compileTime.} =
  when F is Option:
    columnValue(unwrapped(F))
  else:
    columnValue(F)

proc columnObject[T](): bool {.compileTime.} =
  ## Whether `T` is an object whose every field is a scalar, enum or
  ## `DateTime` cell, or an `Option` of one, so it can be decoded a column at
  ## a time.
  when T is object:
    result = fieldKind(T) == DuckType.Invalid
    var probe: T
    for _, field in fieldPairs(probe):
      when not columnField[typeof(field)]():
        result = false
  else:
    result = false

proc columnwiseBlocker*[T](): string {.compileTime.} =
  ## Why `all`, `toSeq` and `toSeqInto` decode `T` a row at a time instead of
  ## a column at a time, or "" when they decode it a column at a time. Names
  ## the first field that prevents it, for example
  ## ``field `tags: seq[string]` ``; a column at a time takes scalar, enum and
  ## `DateTime` fields and `Option`s of them.
  when T is tuple:
    result = "tuples decode a row at a time"
  elif T isnot object:
    result = name(T) & " is not an object"
  elif fieldKind(T) != DuckType.Invalid:
    result = name(T) & " is read as one column value"
  else:
    var probe: T
    for fieldName, field in fieldPairs(probe):
      when not columnField[typeof(field)]():
        if result.len == 0:
          result = "field `" & fieldName & ": " & name(typeof(field)) & "`"

template decodesColumnwise*(T: typedesc): bool =
  ## Whether `all`, `one`, `toSeq` and `toSeqInto` decode `T` a column at a
  ## time (the fast path) rather than a row at a time; `columnwiseBlocker`
  ## says why not. Evaluated at compile time. Two cases decode a row at a time
  ## regardless: the streaming iterators (`rows(T)`, `stream(T)`), and a
  ## result whose only column is a STRUCT decoded into the whole object.
  ## Build with `-d:nimdrakeDecodeHints` for a compiler hint on every type
  ## fetched a row at a time.
  ##
  ## .. code-block:: nim
  ##   static: doAssert decodesColumnwise(Customer), columnwiseBlocker[Customer]()
  columnwiseBlocker[T]().len == 0

proc rejectNulls(view: ColumnView, n: int, valueType: string) =
  ## Raises `ValueError` if any of the first `n` rows of `view` is NULL.
  if not view.validity.isNil:
    for r in 0 ..< n:
      if not view.valid(r):
        raise newException(ValueError,
          "NULL in non-optional field of type " & valueType)

template convertScalar(V: typedesc, x: untyped): untyped =
  when V is int: int(x)
  elif V is uint: uint(x)
  else: x

template setField(obj: untyped, name: static string, value: untyped) =
  ## Assigns `value` to the field called `name` of `obj`.
  for fname, f in fieldPairs(obj):
    when fname == name:
      f = value

template forEachValue(V: typedesc, plan: DecodePlan, slot, n: int,
                      r, value, body: untyped) =
  ## Runs `body` for every non-NULL row `r` among the first `n` rows of node
  ## `slot`, with `value` that row decoded as `V` (an enum, a `DateTime` or a
  ## scalar). The column's kind, NULL mask and enum table are looked up once.
  block:
    let view = plan.slots[slot]
    when V is enum:
      let vec = view.bindAs(DuckType.Enum)
      let table = plan.enumBySlot[slot]
      for r in 0 ..< n:
        if view.valid(r):
          let raw = vec[r].int
          if raw < 0 or raw >= table.len:
            raise newException(ValueError, "ENUM index is outside its schema")
          let value = enumAt[V](table[raw].int)
          body
    elif V is DateTime:
      case view.kind
      of DuckType.Timestamp:
        let vec = view.bindAs(DuckType.Timestamp)
        for r in 0 ..< n:
          if view.valid(r):
            let value = DateTime(vec[r])
            body
      of DuckType.Date:
        let vec = view.bindAs(DuckType.Date)
        for r in 0 ..< n:
          if view.valid(r):
            let value = vec[r]
            body
      of DuckType.TimestampS:
        let vec = view.bindAs(DuckType.TimestampS)
        for r in 0 ..< n:
          if view.valid(r):
            let value = vec[r]
            body
      of DuckType.TimestampMs:
        let vec = view.bindAs(DuckType.TimestampMs)
        for r in 0 ..< n:
          if view.valid(r):
            let value = vec[r]
            body
      of DuckType.TimestampNs:
        let vec = view.bindAs(DuckType.TimestampNs)
        for r in 0 ..< n:
          if view.valid(r):
            let value = vec[r]
            body
      else:
        raise newException(ValueError,
          "cannot decode " & $view.kind & " as DateTime")
    else:
      const kind = fieldKind(V)
      let vec = view.bindAs(kind)
      if view.validity.isNil:
        # No NULL mask: `items` reads the buffer directly.
        var r = 0
        for raw in vec:
          let value = convertScalar(V, raw)
          body
          inc r
      else:
        for r in 0 ..< n:
          if view.valid(r):
            let value = convertScalar(V, vec[r])
            body

proc decodeColumnsInto[T](plan: DecodePlan, destination: var seq[T],
                          base, n: int) =
  ## Column-at-a-time decoding of `T` (see `columnObject`) straight into
  ## `destination[base ..< base + n]`: each column's kind, NULL mask and enum
  ## table are looked up once per chunk, then one loop per field fills that
  ## field of every row. Every field of every row is assigned, so a reused
  ## `destination` keeps nothing from before.
  var probe: T
  var slot = 0
  for name, pfield in fieldPairs(probe):
    type F = typeof(pfield)
    when F is Option:
      type V = unwrapped(F)
      if plan.hasMissing and slot in plan.missing:
        for r in 0 ..< n:
          setField(destination[base + r], name, none(V))
      else:
        let view = plan.slots[slot]
        if not view.validity.isNil:
          for r in 0 ..< n:
            if not view.valid(r):
              setField(destination[base + r], name, none(V))
        forEachValue(V, plan, slot + 1, n, r, value):
          setField(destination[base + r], name, some(value))
    elif scalarField(F):
      # Plain scalars: one running index over the vector (the tightest loop;
      # `forEachValue` costs a few instructions more per cell).
      const kind = fieldKind(F)
      rejectNulls(plan.slots[slot], n, $F)
      var r = base
      for raw in plan.slots[slot].bindAs(kind):
        setField(destination[r], name, convertScalar(F, raw))
        inc r
    else:
      rejectNulls(plan.slots[slot], n, $F)
      forEachValue(F, plan, slot, n, r, value):
        setField(destination[base + r], name, value)
    inc slot, slotsFor(F)

proc decodeChunkInto[T](plan: DecodePlan, destination: var seq[T],
                        base, n: int) =
  ## Decodes `n` rows into `destination[base ..< base + n]`, a column at a
  ## time when `T` allows it (`columnObject`) and a row at a time otherwise.
  when defined(nimdrakeDecodeHints):
    const rowWiseReason = columnwiseBlocker[T]()
    when rowWiseReason.len > 0:
      {.hint: "nimdrake: " & name(T) & " decodes a row at a time: " &
        rowWiseReason.}
  when columnObject[T]():
    if not plan.rootStruct:
      decodeColumnsInto(plan, destination, base, n)
      return
  for row in 0 ..< n:
    decodeRowInto(destination[base + row], plan, row)

proc decodeRowInto[T](destination: var T, plan: DecodePlan,
                      row: int) {.inline.} =
  ## Decodes row `row` straight into a destination value (no temporary object
  ## copy/move per row).
  when T is object:
    if plan.rootStruct:
      discard decodeAt(destination, plan, 0, row)
      return
  var slot = 0
  for _, field in fieldPairs(destination):
    slot = decodeAt[typeof(field)](field, plan, slot, row)

template flatValue(F: typedesc): bool =
  ## Fields the flat row fast path decodes: scalars plus `DateTime`.
  scalarField(F) or F is DateTime

proc flatObject[T](): bool {.compileTime.} =
  ## Whether `T` is an object whose every field is a flat scalar, a
  ## `DateTime` or an `Option` of one (no enums, nested structs, lists or
  ## maps), so a row can be decoded with no per-field plan dispatch.
  when T is object:
    result = fieldKind(T) == DuckType.Invalid
    var probe: T
    for _, field in fieldPairs(probe):
      when typeof(field) is Option:
        if not flatValue(unwrapped(typeof(field))):
          result = false
      elif not flatValue(typeof(field)):
        result = false
  else:
    result = false

template readFlatRaw[F](view: ptr ColumnView, row: int): F =
  ## Reads one non-NULL flat scalar cell straight from the bound view's
  ## buffer, like `readCell` but without the kind check (the plan validated
  ## the kind once), the Vector wrapper/destructor, or the validity check
  ## (the caller checked).
  const kind = fieldKind(F)
  let data = view[].data
  when F is DateTime:
    case view[].kind
    of DuckType.Timestamp:
      DateTime(fromTimestamp(cast[ptr UncheckedArray[int64]](data)[row]))
    of DuckType.Date:
      fromDuckDate(cast[ptr UncheckedArray[int32]](data)[row])
    of DuckType.TimestampS:
      fromDuckTimestampS(cast[ptr UncheckedArray[int64]](data)[row])
    of DuckType.TimestampMs:
      fromDuckTimestampMs(cast[ptr UncheckedArray[int64]](data)[row])
    of DuckType.TimestampNs:
      fromDuckTimestampNs(cast[ptr UncheckedArray[int64]](data)[row])
    else:
      raise newException(ValueError,
        "cannot decode " & $view[].kind & " as DateTime")
  elif F is Timestamp:
    fromTimestamp(cast[ptr UncheckedArray[int64]](data)[row])
  elif F is DecimalType:
    fromDuckDecimal(view[].scale, view[].width, data, row)
  elif F is string:
    decodeDuckString(addr cast[ptr UncheckedArray[duckdb_string_t]](data)[row])
  elif F is seq[byte]:
    decodeDuckBlob(addr cast[ptr UncheckedArray[duckdb_string_t]](data)[row])
  elif F is bool:
    bool(cast[ptr UncheckedArray[uint8]](data)[row])
  elif F is int:
    int(cast[ptr UncheckedArray[nimOf(kind)]](data)[row])
  elif F is uint:
    uint(cast[ptr UncheckedArray[nimOf(kind)]](data)[row])
  elif F is int8 or F is int16 or F is int32 or F is int64 or
      F is uint8 or F is uint16 or F is uint32 or F is uint64:
    cast[ptr UncheckedArray[F]](data)[row]
  elif F is float32 or F is float64:
    cast[ptr UncheckedArray[F]](data)[row]
  else:
    view[].readCell(kind, row)

{.push overflowChecks: off, boundChecks: off.}
proc decodeRowFlat[T: object](plan: DecodePlan, row: int): T {.inline.} =
  ## Row decoder for `flatObject[T]()` objects: every field is read straight
  ## from its bound view, with the slot index known at compile time.
  ## Overflow and bound checks are off: `slot` only steps through the plan's
  ## own slots, which `slotsFor(T)` sized for exactly this field list.
  var slot = 0
  for _, field in fieldPairs(result):
    type F = typeof(field)
    when F is Option:
      type V = unwrapped(F)
      if (plan.hasMissing and slot in plan.missing) or
          not plan.slots[slot].valid(row):
        field = none(V)
      else:
        field = some(readFlatRaw[V](unsafeAddr plan.slots[slot + 1], row))
      inc slot, 1 + slotsFor(V)
    else:
      let view = unsafeAddr plan.slots[slot]
      if not view[].valid(row):
        raise newException(ValueError,
          "NULL in non-optional field of type " & $F)
      when F is DateTime:
        decodeDuckDateInto(field, view[].kind, view[].data, row)
      elif F is DecimalType:
        var d = fromDuckDecimal(view[].scale, view[].width, view[].data, row)
        field.x = d.x
        d.x = nil
      else:
        field = readFlatRaw[F](view, row)
      inc slot
{.pop.}

proc decodeRowAt*[T: object | tuple](plan: DecodePlan, row: int): T {.inline.} =
  ## Decodes one row of a planned chunk; uses the flat fast path when `T` is a
  ## flat object. Internal helper for `rows` and the streaming fetch helpers.
  when T is object:
    when flatObject[T]():
      if not plan.rootStruct:
        return decodeRowFlat[T](plan, row)
  decodeRow[T](plan, row)

proc decodeRow[T](plan: DecodePlan, row: int): T {.inline.} =
  decodeRowInto(result, plan, row)

# ---------------------------------------------------------------------------
# Public surface: toSeq / toSeqInto / rows
# ---------------------------------------------------------------------------

proc toSeqInto*[T: object | tuple](chunk: DataChunk,
                                   destination: var seq[T]) =
  ## Decodes every row of `chunk` into `destination`, replacing its contents.
  ## `T` may be an object or a tuple (matched positionally to the columns).
  let plan = rowPlan[T](chunk)
  destination.setLen(chunk.len)
  statsTimed(decode):
    decodeChunkInto(plan, destination, 0, chunk.len)
  statsCount(rowsDecoded, chunk.len)

proc toSeqInto*[T: object | tuple](resultSet: QResult[Materialized],
                                   destination: var seq[T]) =
  ## Decodes every row of a materialized result into `destination`,
  ## replacing its contents. The destination is sized once from the known
  ## row count. `T` may be an object or a tuple (matched positionally to the
  ## columns).
  destination.setLen(resultSet.rlen)
  var next = 0
  for chunk in resultSet.chunks:
    let plan = rowPlan[T](chunk)
    statsTimed(decode):
      decodeChunkInto(plan, destination, next, chunk.len)
    statsCount(rowsDecoded, chunk.len)
    inc next, chunk.len

proc toSeqInto*[T: object | tuple](resultSet: sink QResult[Streaming],
                                   destination: var seq[T]) =
  ## Drains a streaming result into `destination`, replacing its contents;
  ## each chunk is planned and decoded as it arrives. `T` may be an object or
  ## a tuple (matched positionally to the columns).
  for chunk in items(resultSet):
    let base = destination.len
    let plan = rowPlan[T](chunk)
    destination.setLen(base + chunk.len)
    statsTimed(decode):
      decodeChunkInto(plan, destination, base, chunk.len)
    statsCount(rowsDecoded, chunk.len)

proc toSeqInto*[T: object | tuple](resultSet: var QResult[Streaming],
                                   destination: var seq[T]) =
  ## Consumes a named streaming result by moving it into `toSeqInto`; after
  ## the call `resultSet` is moved-from.
  toSeqInto(move resultSet, destination)

proc toSeq*[T: object | tuple](chunk: DataChunk, _: typedesc[T]): seq[T] =
  ## Decodes every row of `chunk` into a fresh `seq[T]`. `T` may be an object
  ## or a tuple (matched positionally to the columns).
  chunk.toSeqInto(result)

proc toSeq*[T: object | tuple](resultSet: QResult[Materialized],
                               _: typedesc[T]): seq[T] =
  ## Decodes every row of a materialized result into a fresh `seq[T]`. `T`
  ## may be an object or a tuple (matched positionally to the columns).
  resultSet.toSeqInto(result)

proc toSeq*[T: object | tuple](resultSet: sink QResult[Streaming],
                               _: typedesc[T]): seq[T] =
  ## Drains a streaming result into a fresh `seq[T]`. `T` may be an object or
  ## a tuple (matched positionally to the columns).
  resultSet.toSeqInto(result)

proc toSeq*[T: object | tuple](resultSet: var QResult[Streaming],
                               _: typedesc[T]): seq[T] =
  ## Consumes a named streaming result by moving it into `toSeq`; after the
  ## call `resultSet` is moved-from. `T` may be an object or a tuple (matched
  ## positionally to the columns).
  toSeq(move resultSet, T)

iterator rows*[T: object | tuple](chunk: DataChunk, _: typedesc[T]): T =
  ## Yields each row of `chunk` decoded into `T` without building a sequence.
  ## `T` may be an object or a tuple (matched positionally to the columns).
  let plan = rowPlan[T](chunk)
  when flatObject[T]():
    if not plan.rootStruct:
      for row in 0..<chunk.len:
        statsCount(rowsDecoded, 1)
        yield statsTimedValue(decode, decodeRowFlat[T](plan, row))
    else:
      for row in 0..<chunk.len:
        let decoded = statsTimedValue(decode, decodeRow[T](plan, row))
        statsCount(rowsDecoded, 1)
        yield decoded
  else:
    for row in 0..<chunk.len:
      let decoded = statsTimedValue(decode, decodeRow[T](plan, row))
      statsCount(rowsDecoded, 1)
      yield decoded

iterator rows*[T: object | tuple](resultSet: QResult[Materialized],
                                  _: typedesc[T]): T =
  ## Yields each row of a materialized result decoded into `T`. `T` may be an
  ## object or a tuple (matched positionally to the columns).
  for chunk in resultSet.chunks:
    let plan = rowPlan[T](chunk)
    when flatObject[T]():
      if not plan.rootStruct:
        for row in 0..<chunk.len:
          statsCount(rowsDecoded, 1)
          yield statsTimedValue(decode, decodeRowFlat[T](plan, row))
        continue
    for row in 0..<chunk.len:
      let decoded = statsTimedValue(decode, decodeRow[T](plan, row))
      statsCount(rowsDecoded, 1)
      yield decoded

iterator rows*[T: object | tuple](resultSet: QResult[Streaming],
                                  _: typedesc[T]): T =
  ## Yields each row of a streaming result decoded into `T`, planning one
  ## chunk at a time. `T` may be an object or a tuple (matched positionally
  ## to the columns).
  for chunk in items(resultSet):
    let plan = rowPlan[T](chunk)
    when flatObject[T]():
      if not plan.rootStruct:
        for row in 0..<chunk.len:
          statsCount(rowsDecoded, 1)
          yield statsTimedValue(decode, decodeRowFlat[T](plan, row))
        continue
    for row in 0..<chunk.len:
      let decoded = statsTimedValue(decode, decodeRow[T](plan, row))
      statsCount(rowsDecoded, 1)
      yield decoded
