## Raw DuckDB C API helpers for the scenario floors: reading vectors into Nim
## values without NimDrake's fetch path. Same code as the helpers in
## sc_fetch.nim (kept there unchanged).
import ../../src/nimdrake

type Validity* = ptr UncheckedArray[uint64]

template rowValid*(v: Validity, r: int): bool =
  v == nil or ((v[r shr 6] shr (r and 63)) and 1'u64) != 0

proc column*(chunk: duckdb_data_chunk, c: int): (pointer, Validity) =
  let vec = duckdb_data_chunk_get_vector(chunk, c.idx_t)
  (duckdb_vector_get_data(vec), cast[Validity](duckdb_vector_get_validity(vec)))

proc requireValid*(v: Validity, n: int) =
  if v != nil:
    for r in 0 ..< n:
      if not rowValid(v, r):
        raise newException(ValueError, "NULL in a non-optional column")

proc rawString*(data: pointer, r: int): string =
  let s = addr cast[ptr UncheckedArray[duckdb_string_t]](data)[r]
  let length = int(cast[ptr uint32](s)[])
  result = newStringUninit(length)
  if length > 0:
    let src =
      if length <= 12: cast[pointer](cast[uint](s) + 4'u)
      else: cast[pointer](
        cast[ptr struct_duckdb_string_t_value_t_pointer_t](s).ptr_field)
    copyMem(addr result[0], src, length)

proc decimalSpec*(res: var duckdb_result, col: int): (int8, int8) =
  ## (scale, width), the argument order of fromDuckDecimal.
  var lt = duckdb_column_logical_type(addr res, col.idx_t)
  result = (int8(duckdb_decimal_scale(lt)), int8(duckdb_decimal_width(lt)))
  duckdb_destroy_logical_type(addr lt)

template forChunks*(res: var duckdb_result, chunk, n, body: untyped) =
  while true:
    var chunk = duckdb_fetch_chunk(res)
    if chunk == nil: break
    let n = int(duckdb_data_chunk_get_size(chunk))
    body
    duckdb_destroy_data_chunk(addr chunk)

proc rawQuery*(con: Connection, sql: string): duckdb_result =
  if duckdb_query(con.rawHandle, sql.cstring, addr result) != DuckDBSuccess:
    raise newException(AssertionDefect, sql & ": " &
      $duckdb_result_error(addr result))

proc rawExec*(con: Connection, sql: string) =
  var res = rawQuery(con, sql)
  duckdb_destroy_result(addr res)

proc rawPrepare*(con: Connection, sql: string): duckdb_prepared_statement =
  if duckdb_prepare(con.rawHandle, sql.cstring, addr result) != DuckDBSuccess:
    raise newException(AssertionDefect, sql & ": " &
      $duckdb_prepare_error(result))

proc checkExecuted*(state: duckdb_state, res: var duckdb_result) =
  if state != DuckDBSuccess:
    raise newException(AssertionDefect, "execute: " &
      $duckdb_result_error(addr res))
