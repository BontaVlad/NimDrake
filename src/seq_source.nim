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
##
## Performance: a low-cardinality string field that you GROUP BY is much
## faster as a Nim `enum` (labels declared in sorted order keep ORDER BY
## output identical). It registers as an ENUM column stored as a small
## integer, so DuckDB uses a perfect-hash GROUP BY without needing column
## statistics, which a table source cannot supply through the v1 C API (see
## table_scan.nim). Measured on 300k TPC-H lineitems grouped by `shipmode`:
## 3.84 ms as `string`, 1.27 ms as `enum` (a native table: 3.56 ms VARCHAR,
## 1.22 ms ENUM). Trade-off: the column's SQL type is
## ENUM, not VARCHAR.

import std/[macros, options, tables, times]
import nint128
import ./compatibility/uuid4_compat
import /[ffi, types, qresult, codec, ddl, field_writers]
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

type
  SeqColumnLayout = enum
    sclFixed    ## dense buffer in DuckDB's in-memory format, copied per chunk
    sclVarchar  ## UTF-8-checked strings (checked once, at registration)
    sclBytes    ## BLOB bytes

  SeqColumn = object
    ## One field of the snapshot, stored column-wise in DuckDB's format.
    layout: SeqColumnLayout
    elemSize: int             ## bytes per row (sclFixed)
    fixed: seq[byte]          ## rowCount * elemSize bytes (sclFixed)
    strs: seq[string]         ## one value per row (sclVarchar, sclBytes)
    hasNulls: bool
    valid: seq[bool]          ## per row, allocated only when hasNulls

  SeqSource*[T: object] = ref object ## A snapshot-backed `TableSource` over a
    ## `seq[T]`. Create one with `toSeqSource`.
    ##
    ## The snapshot is columnar and pre-converted: each field is encoded once,
    ## at `toSeqSource`, into DuckDB's in-memory format (decimals as scaled
    ## integers, `DateTime` as microseconds, enums as their storage integer,
    ## strings UTF-8-checked). A scan then copies dense column buffers instead
    ## of reading one field from every object and converting it per query
    ## (strided object reads cost 4x a dense column, and the
    ## per-scan `DecimalType`/`DateTime` conversion was most of the rest).
    rowCount: int
    cols: seq[SeqColumn]

  RangeFillFn* = proc(chunk: duckdb_data_chunk, first, last: int): int {.closure, gcsafe.} ## Writes
    ## rows `first ..< last` of a source into `chunk` (starting at chunk row 0)
    ## and returns the row count written.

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


proc fixedElemSize(kt: DuckType, lt: LogicalType): int =
  ## Bytes per value of a fixed-width kind in a DuckDB vector.
  case kt
  of DuckType.Boolean, DuckType.TinyInt, DuckType.UTinyInt: 1
  of DuckType.SmallInt, DuckType.USmallInt: 2
  of DuckType.Integer, DuckType.UInteger, DuckType.Float, DuckType.Date: 4
  of DuckType.BigInt, DuckType.UBigInt, DuckType.Double, DuckType.Timestamp,
      DuckType.TimestampS, DuckType.TimestampMs, DuckType.TimestampNs,
      DuckType.TimestampTz, DuckType.TimestampTzNs, DuckType.Time,
      DuckType.TimeNs, DuckType.TimeTz: 8
  of DuckType.Interval, DuckType.HugeInt, DuckType.UHugeInt, DuckType.UUID: 16
  of DuckType.Decimal:
    let width = int(duckdb_decimal_width(lt.handle))
    if width <= 4: 2 elif width <= 9: 4 elif width <= 18: 8 else: 16
  of DuckType.Enum:
    case cast[DuckType](duckdb_enum_internal_type(lt.handle))
    of DuckType.UTinyInt: 1
    of DuckType.USmallInt: 2
    else: 4
  else:
    raise newException(ValueError,
      "register(seq): no fixed-width layout for column type " & $kt)

proc markNull(col: var SeqColumn, row: int, rowCount: int) {.inline.} =
  if not col.hasNulls:
    col.hasNulls = true
    col.valid = newSeq[bool](rowCount)
    for i in 0 ..< rowCount: col.valid[i] = true
  col.valid[row] = false

proc encodeFixed[kt: static DuckType, F](col: var SeqColumn, buf: var Vector[kt],
    row, rowCount: int, val: F) {.inline.} =
  ## Encodes one value with the same writer the scan used to call per query.
  when F is Option:
    if val.isSome:
      writeScalarValue(buf, row, val.get)
    else:
      markNull(col, row, rowCount)
  else:
    writeScalarValue(buf, row, val)

proc encodeVarlen[F](col: var SeqColumn, row, rowCount: int, val: F) {.inline.} =
  when F is Option:
    if val.isSome:
      encodeVarlen(col, row, rowCount, val.get)
    else:
      markNull(col, row, rowCount)
  elif F is string:
    # Same rule as the vector writer: invalid UTF-8 becomes NULL.
    if val.len > 0 and not isValidUtf8(unsafeAddr val[0], val.len):
      markNull(col, row, rowCount)
    else:
      col.strs[row] = val
  else: # seq[byte]
    var bytes = newString(val.len)
    if val.len > 0:
      copyMem(addr bytes[0], unsafeAddr val[0], val.len)
    col.strs[row] = move bytes

proc toSeqSource*[T: object](values: openArray[T]): SeqSource[T] =
  ## Copies `values` into a new `SeqSource` snapshot, encoded column-wise in
  ## DuckDB's format. Later changes to the original sequence are not visible
  ## to the registered view; call `register` again to refresh it. Raises
  ## `ValueError` when a row holds an uninitialized `DateTime`/`Timestamp`
  ## field value, or a value its column cannot hold (for example a decimal
  ## wider than its `duckDecimal` width): such errors now surface here rather
  ## than when the view is queried.
  for value in values:
    for name, field in fieldPairs(value):
      discard name
      validateSeqFieldValue(field)
  let n = values.len
  result = SeqSource[T](rowCount: n)
  var probe: T
  let structLt = logicalTypeFor(T)
  var idx = 0
  for name, field in fieldPairs(probe):
    checkSeqField[typeof(field)](name)
    const kt: DuckType = fieldDuckType(typeof(field))
    let lt = newLogicalType(duckdb_struct_type_child_type(structLt.handle, idx.idx_t))
    var col: SeqColumn
    when kt == DuckType.Varchar or kt == DuckType.Blob:
      col.layout = (when kt == DuckType.Varchar: sclVarchar else: sclBytes)
      col.strs = newSeq[string](n)
      for i in 0 ..< n:
        for name2, field2 in fieldPairs(values[i]):
          when name2 == name:
            encodeVarlen(col, i, n, field2)
    else:
      col.layout = sclFixed
      col.elemSize = fixedElemSize(kt, lt)
      col.fixed = newSeq[byte](n * col.elemSize)
      if n > 0:
        var buf = bufferVector[kt](addr col.fixed[0], n, lt)
        for i in 0 ..< n:
          for name2, field2 in fieldPairs(values[i]):
            when name2 == name:
              encodeFixed(col, buf, i, n, field2)
    result.cols.add move(col)
    inc idx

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
  knownCardinality(source.rowCount)

{.push overflowChecks: off, boundChecks: off.}
proc fillColumn(col: SeqColumn, vec: duckdb_vector, first, n: int) =
  ## Writes snapshot rows `first ..< first + n` of one column into `vec`
  ## (rows 0 ..< n). The caller checked the range against the snapshot.
  case col.layout
  of sclFixed:
    copyMem(duckdb_vector_get_data(vec),
      unsafeAddr col.fixed[first * col.elemSize], n * col.elemSize)
  of sclVarchar:
    # Strings of <= 12 bytes are stored inline in `duckdb_string_t`; longer
    # ones are copied into the output vector's own string heap, so the output
    # never points into the snapshot. Already UTF-8-checked at registration.
    let slot = cast[ptr UncheckedArray[duckdb_string_t]](duckdb_vector_get_data(vec))
    for r in 0 ..< n:
      let s = unsafeAddr col.strs[first + r]
      let length = s[].len
      if length <= 12:
        slot[r].value.inlined.length = uint32(length)
        let dst = addr slot[r].value.inlined.inlined[0]
        zeroMem(dst, 12)
        if length > 0:
          copyMem(dst, unsafeAddr s[][0], length)
      else:
        duckdb_unsafe_vector_assign_string_element_len(vec, r.idx_t,
          cast[cstring](unsafeAddr s[][0]), length.idx_t)
  of sclBytes:
    for r in 0 ..< n:
      let s = unsafeAddr col.strs[first + r]
      duckdb_vector_assign_string_element_len(vec, r.idx_t,
        cast[cstring](if s[].len > 0: unsafeAddr s[][0] else: nil), s[].len.idx_t)
  if col.hasNulls:
    duckdb_vector_ensure_validity_writable(vec)
    let validity = duckdb_vector_get_validity(vec)
    for r in 0 ..< n:
      if not col.valid[first + r]:
        duckdb_validity_set_row_invalid(validity, r.idx_t)
{.pop.}

proc newRangeProjectedFiller*[T: object](
    source: SeqSource[T], projectedIds: seq[int]): RangeFillFn =
  ## Returns a filler that writes rows `first ..< last` of `source` into a
  ## chunk for the projected columns (output column `i` receives source column
  ## `projectedIds[i]`). Only reads the snapshot, so it is safe to call from
  ## several DuckDB worker threads at once.
  let src = source
  let proj = projectedIds
  result = proc(chunk: duckdb_data_chunk, first, last: int): int {.closure, gcsafe.} =
    let n = last - first
    if n <= 0:
      return 0
    if first < 0 or last > src.rowCount:
      raise newException(IndexDefect, "register(seq): rows " & $first & " ..< " &
        $last & " outside the snapshot of " & $src.rowCount & " rows")
    for outIdx in 0 ..< proj.len:
      let fieldIdx = proj[outIdx]
      if fieldIdx < 0 or fieldIdx >= src.cols.len:
        raise newException(ValueError, "register(seq): invalid projected column index")
      fillColumn(src.cols[fieldIdx],
        duckdb_data_chunk_get_vector(chunk, outIdx.idx_t), first, n)
    n

proc newProjectedFiller*[T: object](
    source: SeqSource[T], projectedIds: seq[int]): FillFn =
  ## Returns a fresh filler that writes only the source columns listed in
  ## `projectedIds` (output column `i` receives source column
  ## `projectedIds[i]`). Each returned filler keeps its own cursor starting at
  ## row 0, so repeated and concurrent scans are independent.
  let rangeFill = source.newRangeProjectedFiller(projectedIds)
  let totalRows = source.rowCount
  var cursor = 0
  result = proc(chunk: duckdb_data_chunk): int {.closure, gcsafe.} =
    if cursor >= totalRows:
      return 0
    let last = min(cursor + VECTOR_SIZE, totalRows)
    result = rangeFill(chunk, cursor, last)
    cursor = last

proc newFiller*[T: object](source: SeqSource[T]): FillFn =
  ## Returns a fresh filler over every column of `source`.
  var ids: seq[int]
  for i in 0 ..< source.cols.len:
    ids.add i
  source.newProjectedFiller(ids)
