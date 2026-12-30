## Writes Nim field values into DuckDB column vectors.
##
## Shared by the scans of Nim sequences (`seq_source`) and the column-wise path
## of `appendRows` (`query`), together with the enum helpers they need.

import std/[enumutils, options, times, typetraits]
import nint128
import ./compatibility/uuid4_compat
import ./compatibility/decimal_compat
import ./codec
import ./qresult
import ./types

proc enumValues*[T: enum](): seq[T] =
  ## The values of enum `T` in ordinal order, which is also the DuckDB ENUM
  ## dictionary order created for `T`.
  when T is HoleyEnum:
    # Qualified: Nim 2.2 looks up a plain `items` where the proc is used, and
    # `enumutils` need not be imported there.
    for value in enumutils.items(T):
      result.add(value)
  else:
    for value in T:
      result.add(value)

proc enumLabels*[T: enum](): seq[string] =
  ## The labels of enum `T` in ordinal (DuckDB ENUM dictionary) order.
  for value in enumValues[T]():
    result.add($value)

proc enumPosition*[T: enum](value: T): int {.inline.} =
  ## Zero-based position of `value` in the DuckDB ENUM dictionary created for
  ## `T`. Compiles to `ord` for enums starting at 0 (minus a constant for
  ## contiguous enums with another start), and to a lookup table built once
  ## per enum type for enums with gaps.
  when T is OrdinalEnum:
    when ord(T.low) == 0:
      ord(value)
    else:
      ord(value) - ord(T.low)
  else:
    const span = ord(T.high) - ord(T.low) + 1
    const positions = block:
      var table: array[span, int32]
      for index, item in enumValues[T]():
        table[ord(item) - ord(T.low)] = int32(index)
      table
    positions[ord(value) - ord(T.low)].int

proc enumAt*[T: enum](position: int): T =
  ## The value at zero-based `position` in the DuckDB ENUM dictionary created
  ## for `T`.
  when T is HoleyEnum:
    const values = enumValues[T]()
    values[position]
  else:
    T(ord(T.low) + position)

proc fieldDuckType*[T](_: typedesc[T]): DuckType =
  ## The `DuckType` a field of type `T` is written as, or `DuckType.Invalid`
  ## when a single column vector cannot hold it.
  when T is Option:
    fieldDuckType(typeof(default(T).get()))
  elif T is DecimalType:
    DuckType.Decimal
  elif T is enum:
    DuckType.Enum
  elif T is seq[byte]:
    DuckType.Blob
  else:
    toDuckType(T)

template seqFieldDuckType*(T: typedesc): static DuckType =
  ## Like `fieldDuckType`, but unsupported types fail at compile time.
  const kind = fieldDuckType(T)
  when kind == DuckType.Invalid:
    {.error: "register(seq): unsupported field type " & $T.}
  kind

proc writeScalarValue*[kt: static DuckType, F](
    w: var Vector[kt], row: int, val: F) {.inline.} =
  ## Writes one non-`Option` object field value to `row` of `w`, converting
  ## Nim-side types to the column's storage (`DateTime` -> TIMESTAMP, `int`
  ## -> BIGINT, enums -> their ENUM position). Raises `ValueError` for an
  ## uninitialized `DateTime`/`Timestamp`. Shared by the append path and the
  ## `register(seq)` snapshot encoder.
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
    w[row] = uint(enumPosition(val))
  else:
    w[row] = val

proc writeFieldValue*[kt: static DuckType, F](
    w: var Vector[kt], row: int, val: F) {.inline.} =
  ## Writes one object field to `row`; `none` becomes `NULL`.
  when F is Option:
    if val.isSome:
      writeScalarValue(w, row, val.get)
    else:
      w.setNull(row)
  else:
    writeScalarValue(w, row, val)
