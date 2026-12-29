## Preview / display helpers for `QResult[Materialized]`.
##
## Provides `renderCell`, `show` (pretty-printed table preview, also `$`) and
## the machine-readable exporters `toJson` and `toCsv` for query results.
## Separated from the core `qresult` module to isolate the `terminaltables` /
## `sequtils` display dependencies from the zero-copy view/query logic.

import std/[sequtils, json]
import terminaltables
import nint128
import ./compatibility/uuid4_compat

import /[ffi, qresult, types, codec, nested]

const
  clipWidth = 20
  nestedClipWidth = 60

proc clipStr(str: string, at: int): string =
  if len(str) > at:
    result = str[0 .. at] & "..."
  else:
    result = str

proc renderCell*(cv: ColumnView, i: int): string =
  ## Renders a single cell for display. Numeric, string, decimal, and UUID
  ## cells read `ColumnView`'s raw buffers directly; every other kind
  ## (temporal, enum, blob, nested) is formatted via `toNimValue`, with nested
  ## values clipped to 60 characters.
  if not cv.valid(i):
    return "NULL"
  case cv.kind
  of DuckType.Boolean:
    result = $bool(cast[ptr UncheckedArray[uint8]](cv.data)[i])
  of DuckType.TinyInt:
    result = $cast[ptr UncheckedArray[int8]](cv.data)[i]
  of DuckType.SmallInt:
    result = $cast[ptr UncheckedArray[int16]](cv.data)[i]
  of DuckType.Integer:
    result = $cast[ptr UncheckedArray[int32]](cv.data)[i]
  of DuckType.BigInt:
    result = $cast[ptr UncheckedArray[int64]](cv.data)[i]
  of DuckType.UTinyInt:
    result = $cast[ptr UncheckedArray[uint8]](cv.data)[i]
  of DuckType.USmallInt:
    result = $cast[ptr UncheckedArray[uint16]](cv.data)[i]
  of DuckType.UInteger:
    result = $cast[ptr UncheckedArray[uint32]](cv.data)[i]
  of DuckType.UBigInt:
    result = $cast[ptr UncheckedArray[uint64]](cv.data)[i]
  of DuckType.Float:
    result = $cast[ptr UncheckedArray[float32]](cv.data)[i]
  of DuckType.Double:
    result = $cast[ptr UncheckedArray[float64]](cv.data)[i]
  of DuckType.Varchar:
    result = decodeDuckString(addr cast[ptr UncheckedArray[duckdb_string_t]](cv.data)[i])
  of DuckType.Bit:
    result = decodeDuckBit(addr cast[ptr UncheckedArray[duckdb_string_t]](cv.data)[i])
  of DuckType.Bignum:
    result = decodeDuckBignum(addr cast[ptr UncheckedArray[duckdb_string_t]](cv.data)[i])
  of DuckType.Variant:
    result = variantPlaceholder
  of DuckType.HugeInt:
    result = $fromHugeInt(cast[ptr UncheckedArray[duckdb_hugeint]](cv.data)[i])
  of DuckType.UHugeInt:
    result = $fromUHugeInt(cast[ptr UncheckedArray[duckdb_uhugeint]](cv.data)[i])
  of DuckType.Decimal:
    let raw = cv.bindAs(DuckType.Decimal).borrowDecimal(i)
    appendDuckDecimal(result, raw[0], raw[2])
  of DuckType.UUID:
    result = $fromDuckUuid(cast[ptr UncheckedArray[duckdb_hugeint]](cv.data)[i])
  else:
    # Temporal, enum, blob, and nested (LIST/STRUCT/MAP/ARRAY/UNION) cells go
    # through the owned `NimValue` materializer; long nested values are
    # clipped so one cell cannot blow up the preview width. A type with no
    # materializer yet still renders as a placeholder instead of failing the
    # whole preview.
    try:
      result = clipStr($cv.toNimValue(i), nestedClipWidth)
    except ValueError:
      result = "<" & $cv.kind & ">"

proc show*(q: QResult[Materialized], maxRows = 20): string =
  ## Pretty-prints at most `maxRows` rows as an aligned Unicode table; column
  ## headers are clipped to 20 chars. Empty results render as "". When the
  ## result has more rows than `maxRows`, a blank separator row is added.
  let colCount = q.columnCount
  if colCount == 0:
    return ""
  let limit = if maxRows < 0: 0 else: maxRows

  var headerStrs = newSeq[string](colCount)
  for i in 0 ..< colCount:
    headerStrs[i] = clipStr(q.meta.columns[i].name, clipWidth)

  var t = newUnicodeTable()
  t.setHeaders(headerStrs.mapIt(newCell(it, pad = 5)))
  t.separateRows = false

  var rowCount = 0
  block outer:
    for chunk in q:
      let chunkLen = chunk.len
      var cvs = newSeq[ColumnView](colCount)
      for ci in 0 ..< colCount:
        cvs[ci] = chunk.vector(ci)
      for ri in 0 ..< chunkLen:
        if rowCount >= limit:
          break outer
        var row = newSeq[string](colCount)
        for ci in 0 ..< colCount:
          row[ci] = renderCell(cvs[ci], ri)
        t.addRow(row)
        inc rowCount

  if q.rlen > limit:
    t.addRow(newSeq[string](colCount))
  result = t.render()

proc `$`*(q: QResult[Materialized]): string =
  ## Pretty-prints the first 20 rows; shorthand for `show(q)`.
  show(q)

proc jsonKey(v: NimValue): string =
  ## Map/struct key text for JSON object members.
  if v.kind == nvString: v.strVal else: $v

proc toJsonValue(v: NimValue): JsonNode =
  ## Converts one materialized cell into a JSON value: numbers, strings,
  ## booleans and null map to their JSON counterparts; lists become arrays;
  ## structs and maps become objects; temporals, decimals, UUIDs, intervals,
  ## enums and blobs become strings using `$`. Unsigned and 128-bit integers
  ## that do not fit in a signed 64-bit JSON integer also become strings.
  case v.kind
  of nvBool:
    result = newJBool(v.boolVal)
  of nvInt:
    result = newJInt(v.intVal)
  of nvUInt:
    if v.uintVal <= 0x7FFF_FFFF_FFFF_FFFF'u64:
      result = newJInt(cast[int64](v.uintVal))
    else:
      result = newJString($v.uintVal)
  of nvHuge:
    let x = v.hugeVal
    if (x.hi == 0 and x.lo <= 0x7FFF_FFFF_FFFF_FFFF'u64) or
        (x.hi == -1 and x.lo >= 0x8000_0000_0000_0000'u64):
      result = newJInt(cast[int64](x.lo))
    else:
      result = newJString($x)
  of nvUHuge:
    let x = v.uhugeVal
    if x.hi == 0'u64 and x.lo <= 0x7FFF_FFFF_FFFF_FFFF'u64:
      result = newJInt(cast[int64](x.lo))
    else:
      result = newJString($x)
  of nvFloat:
    result = newJFloat(v.floatVal)
  of nvString:
    result = newJString(v.strVal)
  of nvNull:
    result = newJNull()
  of nvList:
    result = newJArray()
    for item in v.listVal:
      result.add toJsonValue(item)
  of nvStruct:
    result = newJObject()
    for entry in v.fields:
      result[entry[0]] = toJsonValue(entry[1])
  of nvMap:
    result = newJObject()
    for entry in v.mapVal:
      result[jsonKey(entry[0])] = toJsonValue(entry[1])
  of nvUnion:
    result = newJObject()
    result[v.memberName] = toJsonValue(v.memberVal[])
  of nvEnum, nvUUID, nvTimestamp, nvTimestampS, nvTimestampMs, nvTimestampNs,
      nvDate, nvTime, nvTimeTz, nvTimestampTz, nvTimestampTzNs, nvInterval,
      nvDecimal, nvBlob:
    result = newJString($v)

proc toJson*(q: QResult[Materialized]): JsonNode =
  ## Converts every row of `q` into a JSON object keyed by column name and
  ## returns them as a JSON array. Cells are materialized with `toNimValue`:
  ## numbers, strings, booleans and null become JSON values, lists become
  ## arrays, structs and maps become objects, and temporals, decimals, UUIDs,
  ## intervals, enums and blobs become strings. Unsigned and 128-bit integers
  ## that do not fit in an `int64` are encoded as strings.
  result = newJArray()
  let ncols = q.columnCount
  for chunk in q:
    var cvs = newSeq[ColumnView](ncols)
    for ci in 0 ..< ncols:
      cvs[ci] = chunk.vector(ci)
    for ri in 0 ..< chunk.len:
      var obj = newJObject()
      for ci in 0 ..< ncols:
        let key = q.meta.columns[ci].name
        try:
          obj[key] = toJsonValue(cvs[ci].toNimValue(ri))
        except ValueError:
          obj[key] = newJString("<" & $cvs[ci].kind & ">")
      result.add obj

proc csvField(field: string, sep: char): string =
  ## Quotes a CSV field per RFC 4180 when it contains the separator, a quote,
  ## or a line break; embedded quotes are doubled.
  var needsQuote = false
  for ch in field:
    if ch == sep or ch == '"' or ch == '\n' or ch == '\r':
      needsQuote = true
      break
  if not needsQuote:
    return field
  result = newStringOfCap(field.len + 2)
  result.add '"'
  for ch in field:
    if ch == '"':
      result.add "\"\""
    else:
      result.add ch
  result.add '"'

proc csvCell(cv: ColumnView, i: int): string =
  ## Text of one CSV cell: NULL becomes an empty field; scalar kinds render
  ## like `renderCell`, other kinds use the unclipped `NimValue` formatting.
  if not cv.valid(i):
    return ""
  const scalarKinds = {DuckType.Boolean} + DuckIntegerKind + DuckFloatKind +
    DuckStringKind + {DuckType.HugeInt, DuckType.UHugeInt, DuckType.Decimal,
    DuckType.UUID, DuckType.Bignum, DuckType.Variant}
  if cv.kind in scalarKinds:
    result = renderCell(cv, i)
  else:
    try:
      result = $cv.toNimValue(i)
    except ValueError:
      result = "<" & $cv.kind & ">"

proc toCsv*(q: QResult[Materialized], header = true, sep = ','): string =
  ## Formats `q` as RFC 4180 CSV text with `sep` between columns and `\n`
  ## between records. Fields containing the separator, a double quote, or a
  ## line break are quoted and embedded quotes doubled. NULL cells become
  ## empty fields. With `header = true` (the default) the column names are
  ## written as the first record. An empty result with no columns renders as
  ## "".
  let ncols = q.columnCount
  if ncols == 0:
    return ""
  if header:
    var line = newStringOfCap(64)
    for ci in 0 ..< ncols:
      if ci > 0:
        line.add sep
      line.add csvField(q.meta.columns[ci].name, sep)
    result.add line
    result.add '\n'
  for chunk in q:
    var cvs = newSeq[ColumnView](ncols)
    for ci in 0 ..< ncols:
      cvs[ci] = chunk.vector(ci)
    for ri in 0 ..< chunk.len:
      var line = newStringOfCap(64)
      for ci in 0 ..< ncols:
        if ci > 0:
          line.add sep
        line.add csvField(csvCell(cvs[ci], ri), sep)
      result.add line
      result.add '\n'
