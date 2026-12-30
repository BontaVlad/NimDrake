## Query straight into Nim values: `all`, `one`, `value`, and `stream`.
##
## These helpers wrap `execute` / `executeStreaming` and the struct-mapping
## decoders of the `struct_mapping` module for the common shapes:
##
## - `all(con, T, sql)` — every row of a query as `seq[T]`.
## - `one(con, T, sql)` — zero or one row as `Option[T]`; an error on two.
## - `value(con, T, sql)` — exactly one row and one column as a scalar `T`.
## - `stream(con, T, sql)` — iterate rows lazily as `T` without building a
##   sequence.
##
## Each helper has a second overload taking query arguments (a tuple or
## object). Named placeholders (`$name`) are bound by field name; positional
## placeholders (`?`, `$1`) are bound by position, exactly as in `execute`.
##
## The object helpers (`all`, `one`, `stream`) use the same column-matching
## rules as `rows(T)`: column names match field names case-insensitively,
## extra columns are ignored, and `Option[T]` fields receive NULL or a missing
## column. `value` supports scalar Nim types (`int64`, `int32`, `int`,
## `float64`, `string`, `bool`, `DateTime`, `Timestamp`, `Time`,
## `TimeInterval`, `DecimalType`, `Uuid`, `Int128`/`UInt128`, `seq[byte]`,
## enums) and `Option` of them.

import std/[options, times]
import nint128

import /[types, qresult, database, query, struct_mapping, codec, stats]

type
  Args = (tuple or object)

func scalarKind(T: typedesc): DuckType =
  ## The DuckDB kind a scalar Nim type maps to; `DecimalType` reads any
  ## `DECIMAL(w, s)` column, matching the struct-mapping rules.
  when T is DecimalType:
    DuckType.Decimal
  else:
    toDuckType(T)

proc checkValueKind[T](view: ColumnView) =
  ## Compile-time and runtime type validation for `value[T]` against one
  ## column view. Unsupported types are rejected at compile time; a column of
  ## the wrong kind raises `ValueError`.
  when T is Option:
    type Inner = typeof(default(T).get())
    checkValueKind[Inner](view)
  elif T is DateTime:
    if view.kind notin {DuckType.Timestamp, DuckType.Date, DuckType.TimestampS,
        DuckType.TimestampMs, DuckType.TimestampNs}:
      raise newException(ValueError,
        "cannot decode " & $view.kind & " as DateTime")
  elif T is ZonedTime:
    if view.kind notin {DuckType.TimeTz, DuckType.TimestampTz,
        DuckType.TimestampTzNs}:
      raise newException(ValueError,
        "cannot decode " & $view.kind & " as ZonedTime")
  else:
    const kind = scalarKind(T)
    when kind == DuckType.Invalid:
      {.error: "value() does not support " & $T.}
    elif kind in DuckComplexKind:
      {.error: "value() supports scalar types only; " & $T &
        " maps to " & $kind & " (use all/one for objects)."}
    else:
      if view.kind != kind:
        raise newException(ValueError,
          "cannot decode " & $view.kind & " as " & $T)

proc decodeScalarValue[T](view: ColumnView, row: int): T =
  ## Decodes one cell into scalar `T` (or `Option[T]`). NULL raises
  ## `ValueError` unless the target is an `Option`.
  when T is Option:
    type Inner = typeof(default(T).get())
    if not view.valid(row):
      result = none(Inner)
    else:
      result = some(decodeScalarValue[Inner](view, row))
  elif T is DateTime:
    case view.kind
    of DuckType.Timestamp:
      result = DateTime(view.bindAs(DuckType.Timestamp)[row])
    of DuckType.Date:
      result = view.bindAs(DuckType.Date)[row]
    of DuckType.TimestampS:
      result = view.bindAs(DuckType.TimestampS)[row]
    of DuckType.TimestampMs:
      result = view.bindAs(DuckType.TimestampMs)[row]
    of DuckType.TimestampNs:
      result = view.bindAs(DuckType.TimestampNs)[row]
    else:
      raise newException(ValueError,
        "cannot decode " & $view.kind & " as DateTime")
  elif T is ZonedTime:
    if not view.valid(row):
      raise newException(ValueError,
        "NULL in non-optional value of type " & $T)
    case view.kind
    of DuckType.TimeTz:
      result = view.bindAs(DuckType.TimeTz)[row]
    of DuckType.TimestampTz:
      result = view.bindAs(DuckType.TimestampTz)[row]
    of DuckType.TimestampTzNs:
      result = view.bindAs(DuckType.TimestampTzNs)[row]
    else:
      raise newException(ValueError,
        "cannot decode " & $view.kind & " as ZonedTime")
  else:
    if not view.valid(row):
      raise newException(ValueError,
        "NULL in non-optional value of type " & $T)
    const kind = scalarKind(T)
    let values = view.bindAs(kind)
    when T is int:
      result = int(values[row])
    elif T is uint:
      result = uint(values[row])
    else:
      result = values[row]

proc valueFrom[T](q: QResult[Materialized], _: typedesc[T]): T =
  ## Validates one-row/one-column shape and decodes the single cell.
  if q.columnCount != 1:
    raise newException(ValueError,
      "value() expected exactly one column, got " & $q.columnCount)
  if q.rlen != 1:
    raise newException(ValueError,
      "value() expected exactly one row, got " & $q.rlen)
  for chunk in q.chunks:
    if chunk.len > 0:
      let view = chunk.vector(0)
      checkValueKind[T](view)
      return decodeScalarValue[T](view, 0)
  raise newException(ValueError, "value() expected exactly one row, got 0")

proc oneFrom[T: object](q: QResult[Materialized],
    _: typedesc[T]): Option[T] =
  ## Validates the row count and decodes the single row, if present.
  if q.rlen > 1:
    raise newException(ValueError,
      "one() expected at most one row, got " & $q.rlen)
  if q.rlen == 0:
    return none(T)
  let rows = q.toSeq(T)
  some(rows[0])

# ---------------------------------------------------------------------------
# Public surface
# ---------------------------------------------------------------------------

proc all*[T: object](con: Connection, _: typedesc[T], sql: string): seq[T] =
  ## Runs `sql` and decodes every row into `T`.
  con.execute(sql).toSeq(T)

proc all*[T: object, A: Args](con: Connection, _: typedesc[T], sql: string,
    args: A): seq[T] =
  ## Runs `sql` with query arguments `args` and decodes every row into `T`.
  con.execute(sql, args).toSeq(T)

proc one*[T: object](con: Connection, _: typedesc[T], sql: string): Option[T] =
  ## Runs `sql` and returns the single row decoded into `T`, `none(T)` when
  ## the query returns no rows. Raises `ValueError` when it returns more than
  ## one row.
  oneFrom(con.execute(sql), T)

proc one*[T: object, A: Args](con: Connection, _: typedesc[T], sql: string,
    args: A): Option[T] =
  ## Runs `sql` with query arguments `args` and returns the single row
  ## decoded into `T`, `none(T)` for no rows, or raises `ValueError` for more
  ## than one row.
  oneFrom(con.execute(sql, args), T)

proc value*[T](con: Connection, _: typedesc[T], sql: string): T =
  ## Runs `sql` and returns its single cell as `T`. The query must return
  ## exactly one row and one column (otherwise `ValueError`). `T` is a scalar
  ## Nim type mapped to the column's DuckDB kind (for example `int64` reads a
  ## `BIGINT`, `DecimalType` reads any `DECIMAL`, `DateTime` reads `DATE` or a
  ## timestamp); a NULL cell raises `ValueError` unless `T` is `Option[U]`.
  valueFrom(con.execute(sql), T)

proc value*[T; A: Args](con: Connection, _: typedesc[T], sql: string,
    args: A): T =
  ## Runs `sql` with query arguments `args` and returns its single cell as
  ## `T`. Requires exactly one row and one column; see the no-argument
  ## overload for the type and NULL rules.
  valueFrom(con.execute(sql, args), T)

template streamRows(resultSet: QResult[Streaming], T: typedesc) =
  ## Yields each row of `resultSet` decoded into `T`; expands inside the
  ## `stream` iterators so each row is moved once, not through a nested yield.
  let res = resultSet
  for chunk in items(res):
    let plan = rowPlan[T](chunk)
    for row in 0..<chunk.len:
      statsCount(rowsDecoded, 1)
      yield statsTimedValue(decode, decodeRowAt[T](plan, row))

iterator stream*[T: object](con: Connection, _: typedesc[T], sql: string): T =
  ## Prepares `sql` and yields each row decoded into `T` without building a
  ## sequence; the result streams chunk by chunk. The connection stays busy
  ## until the loop ends.
  let stmt = con.newStatement(sql)
  streamRows(con.executeStreaming(stmt), T)

iterator stream*[T: object, A: Args](con: Connection, _: typedesc[T],
    sql: string, args: A): T =
  ## Executes `sql` with `args`, using the statement cache if it is on, and yields each
  ## row decoded into `T` lazily. See the no-argument overload for streaming
  ## semantics.
  streamRows(con.executeStreaming(sql, args), T)
