## Preview / display helpers for `QResult[Materialized]`.
##
## Provides `renderCell`, `show` (pretty-printed table preview, also `$`) and
## the machine-readable exporters `toJson` and `toCsv` for query results.
## Separated from the core `qresult` module to isolate the `terminaltables` /
## `sequtils` display dependencies from the zero-copy view/query logic.

import std/[sequtils, json, formatfloat]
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

# ---------------------------------------------------------------------------
# toJsonString — direct-to-string JSON writer
# ---------------------------------------------------------------------------
#
# `toJson` builds a `JsonNode` tree (one ref per cell, one OrderedTable per
# row) and then `$` walks it again; `toJsonString` writes the same bytes
# directly from the chunk vectors into one preallocated string.
#
# The escaping rules are std/json's `escapeJsonUnquoted` (stdlib pure/json.nim
# :674-688): the same characters, the same "\\u000b" for VT, the same uppercase
# two-digit hex for 0x0E..0x1F, and bytes >= 0x80 passed through untouched.
# The string writer uses treeform/jsony's dumpHook technique (jsony.nim:713-771,
# MIT): scan for characters needing escape and copy whole unescaped spans with
# one `copyMem` instead of appending character by character. The integer
# writer is jsony's two-digits-at-a-time dumpNumberFast (jsony.nim:654-690)
# adapted to `int64`/`uint64`.

const
  jsonUpperHex = "0123456789ABCDEF"
  jsonDigitPairs = block:
    ## "00", "01", ... "99": two decimal digits per index (jsony.nim:655).
    var s = ""
    for i in 0 ..< 100:
      if ($i).len == 1:
        s.add '0'
      s.add $i
    s

proc appendRawBytes(result: var string, src: pointer, n: int) {.inline.} =
  ## Appends `n` bytes from `src` to `result` in one bulk write.
  if n <= 0:
    return
  when declared(beginStore):
    let oldLen = result.len
    let dst = beginStore(result, oldLen + n, oldLen)
    copyMem(dst, src, n)
    endStore(result)
  else:
    let oldLen = result.len
    result.setLen(oldLen + n)
    copyMem(addr result[oldLen], src, n)

template addJsonEscape(result: var string, c: char) =
  case c
  of '\L': result.add "\\n"
  of '\b': result.add "\\b"
  of '\f': result.add "\\f"
  of '\t': result.add "\\t"
  of '\v': result.add "\\u000b"
  of '\r': result.add "\\r"
  of '"': result.add "\\\""
  of '\0'..'\7':
    result.add "\\u000"
    result.add char(ord('0') + ord(c))
  of '\14'..'\31':
    result.add "\\u00"
    result.add jsonUpperHex[ord(c) shr 4]
    result.add jsonUpperHex[ord(c) and 0xf]
  of '\\': result.add "\\\\"
  else: discard

proc escapeJsonBytesBulk(result: var string, src: pointer, n: int) =
  ## jsony-style scan + bulk copy (jsony.nim:713-771), with std/json's escape
  ## table.
  if n <= 0:
    return
  let p = cast[ptr UncheckedArray[char]](src)
  var i = 0
  var copyStart = 0
  while i < n:
    let c = p[i]
    if c >= ' ' and c != '"' and c != '\\':
      inc i
      continue
    if i > copyStart:
      appendRawBytes(result, cast[pointer](addr p[copyStart]), i - copyStart)
    addJsonEscape(result, c)
    inc i
    copyStart = i
  if n > copyStart:
    appendRawBytes(result, cast[pointer](addr p[copyStart]), n - copyStart)

proc escapeJsonBytes(result: var string, src: pointer, n: int) {.inline.} =
  ## Chosen over a std/json-style per-byte `add` loop (measured 12.98 ms vs
  ## 18.92 ms CPU per customer export, see benchmarks/reports/2026-12-29-json-export.md).
  escapeJsonBytesBulk(result, src, n)

proc writeJsonEscapedString(result: var string, s: string) =
  result.add '"'
  if s.len > 0:
    escapeJsonBytes(result, cast[pointer](unsafeAddr s[0]), s.len)
  result.add '"'

proc addJsonUInt(result: var string, v: uint64) =
  ## Writes the decimal digits of `v` (jsony.nim:666, `dumpNumberFast`).
  if v == 0:
    result.add '0'
    return
  var digits: array[20, char]
  var x = v
  var p = 0
  while x != 0:
    let idx = int(x mod 100)
    digits[p] = jsonDigitPairs[idx * 2 + 1]
    inc p
    digits[p] = jsonDigitPairs[idx * 2]
    inc p
    x = x div 100
  if digits[p - 1] == '0':
    dec p
  let oldLen = result.len
  when declared(beginStore):
    let dst = beginStore(result, oldLen + p, oldLen)
    for j in 0 ..< p:
      dst[j] = digits[p - 1 - j]
    endStore(result)
  else:
    result.setLen(oldLen + p)
    for j in 0 ..< p:
      result[oldLen + j] = digits[p - 1 - j]

proc addJsonInt(result: var string, v: int64) =
  if v < 0:
    result.add '-'
    addJsonUInt(result, 0'u64 - cast[uint64](v))
  else:
    addJsonUInt(result, cast[uint64](v))

proc writeJsonValue(result: var string, v: NimValue) =
  ## Mirrors `toJsonValue` + `$` without building a `JsonNode` tree.
  case v.kind
  of nvBool:
    result.add(if v.boolVal: "true" else: "false")
  of nvInt:
    addJsonInt(result, v.intVal)
  of nvUInt:
    if v.uintVal <= 0x7FFF_FFFF_FFFF_FFFF'u64:
      addJsonInt(result, cast[int64](v.uintVal))
    else:
      result.add '"'
      addJsonUInt(result, v.uintVal)
      result.add '"'
  of nvHuge:
    let x = v.hugeVal
    if (x.hi == 0 and x.lo <= 0x7FFF_FFFF_FFFF_FFFF'u64) or
        (x.hi == -1 and x.lo >= 0x8000_0000_0000_0000'u64):
      addJsonInt(result, cast[int64](x.lo))
    else:
      writeJsonEscapedString(result, $x)
  of nvUHuge:
    let x = v.uhugeVal
    if x.hi == 0'u64 and x.lo <= 0x7FFF_FFFF_FFFF_FFFF'u64:
      addJsonInt(result, cast[int64](x.lo))
    else:
      writeJsonEscapedString(result, $x)
  of nvFloat:
    result.addFloat(v.floatVal)
  of nvString:
    writeJsonEscapedString(result, v.strVal)
  of nvNull:
    result.add "null"
  of nvList:
    result.add '['
    for i, item in v.listVal:
      if i > 0:
        result.add ','
      writeJsonValue(result, item)
    result.add ']'
  of nvStruct:
    result.add '{'
    for i, entry in v.fields:
      if i > 0:
        result.add ','
      writeJsonEscapedString(result, entry[0])
      result.add ':'
      writeJsonValue(result, entry[1])
    result.add '}'
  of nvMap:
    result.add '{'
    for i, entry in v.mapVal:
      if i > 0:
        result.add ','
      let key = if entry[0].kind == nvString: entry[0].strVal else: $entry[0]
      writeJsonEscapedString(result, key)
      result.add ':'
      writeJsonValue(result, entry[1])
    result.add '}'
  of nvUnion:
    result.add '{'
    writeJsonEscapedString(result, v.memberName)
    result.add ':'
    writeJsonValue(result, v.memberVal[])
    result.add '}'
  of nvEnum, nvUUID, nvTimestamp, nvTimestampS, nvTimestampMs, nvTimestampNs,
      nvDate, nvTime, nvTimeTz, nvTimestampTz, nvTimestampTzNs, nvInterval,
      nvDecimal, nvBlob:
    writeJsonEscapedString(result, $v)

proc writeJsonCell(result: var string, cv: ColumnView, i: int) =
  ## Hot path: scalar kinds read the ColumnView buffers directly (like
  ## `renderCell`); every other kind materializes one `NimValue` and writes it
  ## with `writeJsonValue`. Unknown kinds fall back to `<KIND>`.
  if not cv.valid(i):
    result.add "null"
    return
  case cv.kind
  of DuckType.Boolean:
    result.add(if cast[ptr UncheckedArray[uint8]](cv.data)[i] != 0: "true"
               else: "false")
  of DuckType.TinyInt:
    addJsonInt(result, int64(cast[ptr UncheckedArray[int8]](cv.data)[i]))
  of DuckType.SmallInt:
    addJsonInt(result, int64(cast[ptr UncheckedArray[int16]](cv.data)[i]))
  of DuckType.Integer:
    addJsonInt(result, int64(cast[ptr UncheckedArray[int32]](cv.data)[i]))
  of DuckType.BigInt:
    addJsonInt(result, cast[ptr UncheckedArray[int64]](cv.data)[i])
  of DuckType.UTinyInt:
    addJsonInt(result, int64(cast[ptr UncheckedArray[uint8]](cv.data)[i]))
  of DuckType.USmallInt:
    addJsonInt(result, int64(cast[ptr UncheckedArray[uint16]](cv.data)[i]))
  of DuckType.UInteger:
    addJsonInt(result, int64(cast[ptr UncheckedArray[uint32]](cv.data)[i]))
  of DuckType.UBigInt:
    let u = cast[ptr UncheckedArray[uint64]](cv.data)[i]
    if u <= 0x7FFF_FFFF_FFFF_FFFF'u64:
      addJsonInt(result, cast[int64](u))
    else:
      result.add '"'
      addJsonUInt(result, u)
      result.add '"'
  of DuckType.Float:
    result.addFloat(float64(cast[ptr UncheckedArray[float32]](cv.data)[i]))
  of DuckType.Double:
    result.addFloat(cast[ptr UncheckedArray[float64]](cv.data)[i])
  of DuckType.Varchar:
    let r = cv.bindAs(DuckType.Varchar).borrow(i)
    result.add '"'
    if r.len > 0:
      escapeJsonBytes(result, r.data, r.len)
    result.add '"'
  of DuckType.Decimal:
    let raw = cv.bindAs(DuckType.Decimal).borrowDecimal(i)
    result.add '"'
    appendDuckDecimal(result, raw[0], raw[2])
    result.add '"'
  else:
    try:
      writeJsonValue(result, cv.toNimValue(i))
    except ValueError:
      writeJsonEscapedString(result, "<" & $cv.kind & ">")

proc estimateJsonCapacity(q: QResult[Materialized]): int =
  ## Conservative capacity estimate: exact key bytes, sampled VARCHAR payload
  ## bytes from the first chunk, upper bounds for the remaining kinds. If it
  ## underestimates, the string still grows normally.
  let ncols = q.columnCount
  if q.rlen <= 0 or q.chunks.len == 0 or ncols == 0:
    return 2
  var rowFixed = ncols + 1 # braces and commas
  for ci in 0 ..< ncols:
    rowFixed += q.meta.columns[ci].name.len + 3 # quotes + colon
  var perRow = rowFixed
  let sample = q.chunks[0]
  let sampleRows = sample.len
  for ci in 0 ..< ncols:
    let cv = sample.vector(ci)
    case cv.kind
    of DuckType.Varchar:
      var sum = 0
      if sampleRows > 0:
        let v = cv.bindAs(DuckType.Varchar)
        for i in 0 ..< sampleRows:
          if cv.valid(i):
            sum += v.borrow(i).len + 2
          else:
            sum += 4
        perRow += (sum + sampleRows - 1) div sampleRows
      else:
        perRow += 8
    of DuckType.Boolean: perRow += 5
    of DuckType.TinyInt, DuckType.UTinyInt: perRow += 4
    of DuckType.SmallInt, DuckType.USmallInt: perRow += 6
    of DuckType.Integer, DuckType.UInteger: perRow += 11
    of DuckType.BigInt, DuckType.UBigInt: perRow += 22
    of DuckType.Float, DuckType.Double: perRow += 24
    of DuckType.Decimal: perRow += int(cv.width) + 4
    of DuckType.UUID: perRow += 38
    of DuckType.Bignum: perRow += 48
    else: perRow += 40
  let estimate = 2 + q.rlen * perRow + (q.rlen * perRow shr 4)
  if estimate < 2: 2 else: estimate

proc toJsonString*(q: QResult[Materialized]): string =
  ## Serializes `q` to compact JSON text, byte-identical to `$q.toJson()`, by
  ## writing directly from the chunk vectors into one preallocated string.
  ## Scalar cells (booleans, integers, floats, VARCHAR and DECIMAL) are read
  ## from the `ColumnView` without materializing a `NimValue`; nested,
  ## temporal, enum, UUID, BIT, BIGNUM, GEOMETRY, VARIANT and unknown kinds
  ## use the same formatting as `toJson`.
  let ncols = q.columnCount
  result = newStringOfCap(estimateJsonCapacity(q))
  result.add '['
  # Escaped `"column":` prefixes are the same for every row: build once.
  var keyColons = newSeq[string](ncols)
  for ci in 0 ..< ncols:
    var k = newStringOfCap(q.meta.columns[ci].name.len + 4)
    writeJsonEscapedString(k, q.meta.columns[ci].name)
    k.add ':'
    keyColons[ci] = k
  var cvs = newSeq[ColumnView](ncols)
  var first = true
  for chunk in q:
    for ci in 0 ..< ncols:
      cvs[ci] = chunk.vector(ci)
    for ri in 0 ..< chunk.len:
      if first:
        first = false
      else:
        result.add ','
      result.add '{'
      for ci in 0 ..< ncols:
        if ci > 0:
          result.add ','
        result.add keyColons[ci]
        writeJsonCell(result, cvs[ci], ri)
      result.add '}'
  result.add ']'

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

proc addCsvBytes(dst: var string, src: pointer, n: int, sep: char) =
  ## Appends one field's bytes, quoted per RFC 4180 only when it contains the
  ## separator, a quote or a line break (same rule as `csvField`), straight
  ## into `dst`: no per-cell string.
  if n <= 0:
    return
  let p = cast[ptr UncheckedArray[char]](src)
  var needsQuote = false
  for k in 0 ..< n:
    let ch = p[k]
    if ch == sep or ch == '"' or ch == '\n' or ch == '\r':
      needsQuote = true
      break
  if not needsQuote:
    appendRawBytes(dst, src, n)
    return
  dst.add '"'
  var start = 0
  for k in 0 ..< n:
    if p[k] == '"':
      appendRawBytes(dst, addr p[start], k + 1 - start)  # includes the quote
      dst.add '"'                                       # doubled
      start = k + 1
  if n > start:
    appendRawBytes(dst, addr p[start], n - start)
  dst.add '"'

proc writeCsvCell(dst: var string, cv: ColumnView, i: int, sep: char) =
  ## Writes one CSV cell into `dst`, byte-identical to
  ## `csvField(csvCell(cv, i), sep)`: integers, VARCHAR, DECIMAL and BOOLEAN
  ## directly from the vector buffers; every other kind through `csvCell`.
  ## The old path built two or three strings per cell and one per row; it was
  ## ~40% of `toCsv` time.
  if not cv.valid(i):
    return
  case cv.kind
  of DuckType.Boolean:
    dst.add(if cast[ptr UncheckedArray[uint8]](cv.data)[i] != 0: "true" else: "false")
  of DuckType.TinyInt:
    addJsonInt(dst, int64(cast[ptr UncheckedArray[int8]](cv.data)[i]))
  of DuckType.SmallInt:
    addJsonInt(dst, int64(cast[ptr UncheckedArray[int16]](cv.data)[i]))
  of DuckType.Integer:
    addJsonInt(dst, int64(cast[ptr UncheckedArray[int32]](cv.data)[i]))
  of DuckType.BigInt:
    addJsonInt(dst, cast[ptr UncheckedArray[int64]](cv.data)[i])
  of DuckType.UTinyInt:
    addJsonUInt(dst, uint64(cast[ptr UncheckedArray[uint8]](cv.data)[i]))
  of DuckType.USmallInt:
    addJsonUInt(dst, uint64(cast[ptr UncheckedArray[uint16]](cv.data)[i]))
  of DuckType.UInteger:
    addJsonUInt(dst, uint64(cast[ptr UncheckedArray[uint32]](cv.data)[i]))
  of DuckType.UBigInt:
    addJsonUInt(dst, cast[ptr UncheckedArray[uint64]](cv.data)[i])
  of DuckType.Varchar:
    let r = cv.bindAs(DuckType.Varchar).borrow(i)
    addCsvBytes(dst, r.data, r.len, sep)
  of DuckType.Decimal:
    # digits, '-' and '.' only: never needs quoting (unless sep is one of them)
    if sep in {'0'..'9', '-', '.'}:
      let s = csvCell(cv, i)
      dst.add csvField(s, sep)
    else:
      let raw = cv.bindAs(DuckType.Decimal).borrowDecimal(i)
      appendDuckDecimal(dst, raw[0], raw[2])
  else:
    let s = csvCell(cv, i)
    if s.len > 0:
      addCsvBytes(dst, unsafeAddr s[0], s.len, sep)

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
      for ci in 0 ..< ncols:
        if ci > 0:
          result.add sep
        writeCsvCell(result, cvs[ci], ri, sep)
      result.add '\n'
