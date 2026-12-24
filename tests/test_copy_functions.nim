import std/[os, options, strutils, tables]
import unittest2
import ../src/nimdrake
import ../src/table_functions as tf

# ---------------------------------------------------------------------------
# A small line-based format:
#   <id>|<name>\n   with "comma" (default) or "pipe" as `sep`, "\N" for NULL.
# ---------------------------------------------------------------------------

type
  LinesState {.acyclic.} = ref object of RootObj
    path: string
    delim: char
    lines: seq[string]

  ReadRow = tuple[id: Option[int64], name: Option[string]]

  ReadBindData {.acyclic.} = ref object
    rows: seq[ReadRow]
    meta: ChunkMeta

  ReadInitData {.acyclic.} = ref object
    pos: int

proc delimFor(sep: string): char =
  case sep
  of "comma": ','
  of "pipe": '|'
  else: raise newException(ValueError, "unknown sep value: " & sep)

proc openLines(ctx: CopyContext): LinesState =
  if ctx.columns.len != 2 or ctx.columns[0].toDuckType != DuckType.BigInt or
      ctx.columns[1].toDuckType != DuckType.Varchar:
    raise newException(
      ValueError, "lines format requires (BIGINT, VARCHAR) input columns")
  let delim = delimFor(ctx.options.getOrDefault("sep", "comma"))
  result = LinesState(path: ctx.filePath, delim: delim)

proc writeLines(state: LinesState, chunk: DataChunk) =
  let ids = chunk.bindAs(0, DuckType.BigInt)
  let names = chunk.bindAs(1, DuckType.Varchar)
  for i in 0 ..< ids.len:
    let id = if ids.valid(i): $ids[i] else: "\\N"
    let name = if names.valid(i): names[i] else: "\\N"
    state.lines.add id & $state.delim & name

proc closeLines(state: LinesState) =
  let text =
    if state.lines.len == 0: ""
    else: state.lines.join("\n") & "\n"
  writeFile(state.path, text)

proc openBoom(ctx: CopyContext): LinesState =
  raise newException(ValueError, "open boom")

proc writeBoom(state: LinesState, chunk: DataChunk) =
  raise newException(ValueError, "write boom")

proc closeBoom(state: LinesState) =
  raise newException(ValueError, "close boom")

proc noopWrite(state: LinesState, chunk: DataChunk) = discard
proc noopClose(state: LinesState) = discard

# ---------------------------------------------------------------------------
# COPY FROM reader as a table function over the target table's schema.
# ---------------------------------------------------------------------------

proc destroyReadBind(p: pointer) {.cdecl.} =
  registerForeignThread()
  try:
    if p != nil:
      GC_unref(cast[ReadBindData](p))
  except Exception:
    discard

proc destroyReadInit(p: pointer) {.cdecl.} =
  registerForeignThread()
  try:
    if p != nil:
      GC_unref(cast[ReadInitData](p))
  except Exception:
    discard

proc takeString(v: duckdb_value): string =
  if v == nil or duckdb_is_null_value(v):
    return ""
  let s = duckdb_get_varchar(v)
  if s != nil:
    result = $s
    duckdb_free(cast[pointer](s))

proc parseLines(path: string, delim: char): seq[ReadRow] =
  for line in lines(path):
    let cut = line.find(delim)
    if cut < 0:
      raise newException(ValueError, "malformed line: " & line)
    let idPart = line[0 ..< cut]
    let namePart = line[cut + 1 .. ^1]
    let id =
      if idPart == "\\N": none(int64)
      else: some(parseBiggestInt(idPart))
    let name =
      if namePart == "\\N": none(string)
      else: some(namePart)
    result.add (id, name)

proc readBind(info: BindInfo) {.cdecl.} =
  let raw = info.handle
  let count = duckdb_table_function_bind_get_result_column_count(raw).int
  if count != 2:
    raise newException(
      ValueError, "lines format requires 2 target columns, got " & $count)
  var columns = newSeq[LogicalType](count)
  var metaCols = newSeq[Column](count)
  for i in 0 ..< count:
    let namePtr = duckdb_table_function_bind_get_result_column_name(raw, i.idx_t)
    let colName = if namePtr == nil: "" else: $namePtr
    columns[i] = newLogicalType(
      duckdb_table_function_bind_get_result_column_type(raw, i.idx_t))
    metaCols[i] = newColumn(colName, columns[i], i)
  if columns[0].toDuckType != DuckType.BigInt or
      columns[1].toDuckType != DuckType.Varchar:
    raise newException(
      ValueError, "lines format requires (BIGINT, VARCHAR) target columns")

  let pathVal = info.getParameter(0)
  let path =
    if pathVal == nil: ""
    else: takeString(pathVal)
  if pathVal != nil:
    duckdb_destroy_value(pathVal.addr)

  let sepVal = info.getNamedParameter("sep")
  var sep = "comma"
  if sepVal != nil:
    if not duckdb_is_null_value(sepVal):
      sep = takeString(sepVal)
    duckdb_destroy_value(sepVal.addr)

  let rows = parseLines(path, delimFor(sep))
  let bindData = ReadBindData(rows: rows, meta: newChunkMeta(metaCols))
  GC_ref(bindData)
  info.setBindData(cast[pointer](bindData), destroyReadBind)

proc readInit(info: InitInfo) {.cdecl.} =
  let initData = ReadInitData(pos: 0)
  GC_ref(initData)
  info.setInitData(cast[pointer](initData), destroyReadInit)

proc readMain(info: tf.FunctionInfo, chunk: duckdb_data_chunk) {.cdecl.} =
  let bindData = cast[ReadBindData](info.getBindData())
  let initData = cast[ReadInitData](info.getInitData())
  let n = min(bindData.rows.len - initData.pos, 2048)
  let idVec = duckdb_data_chunk_get_vector(chunk, 0)
  let nameVec = duckdb_data_chunk_get_vector(chunk, 1)
  let ids = cast[ptr UncheckedArray[int64]](duckdb_vector_get_data(idVec))
  var idValidity: ptr uint64 = nil
  var nameValidity: ptr uint64 = nil
  for j in 0 ..< n:
    let row = bindData.rows[initData.pos + j]
    if row.id.isSome:
      ids[j] = row.id.get
    else:
      if idValidity == nil:
        duckdb_vector_ensure_validity_writable(idVec)
        idValidity = duckdb_vector_get_validity(idVec)
      duckdb_validity_set_row_invalid(idValidity, j.idx_t)
    if row.name.isSome:
      duckdb_vector_assign_string_element(
        nameVec, j.idx_t, row.name.get.cstring)
    else:
      if nameValidity == nil:
        duckdb_vector_ensure_validity_writable(nameVec)
        nameValidity = duckdb_vector_get_validity(nameVec)
      duckdb_validity_set_row_invalid(nameValidity, j.idx_t)
  initData.pos += n
  duckdb_data_chunk_set_size(chunk, n.idx_t)

proc linesReader(): TableFunction =
  result = newTableFunction(
    name = "read_lines_file",
    parameters = @[newLogicalType(DuckType.Varchar)],
    bindProc = readBind,
    initProc = readInit,
    mainProc = readMain,
  )
  let sepType = newLogicalType(DuckType.Varchar)
  duckdb_table_function_add_named_parameter(result.handle, "sep", sepType.handle)

proc registerLines(conn: Connection) =
  conn.registerCopyTo("lines", openLines, writeLines, closeLines)

proc registerBoth(conn: Connection) =
  conn.registerCopyTo("lines", openLines, writeLines, closeLines, linesReader())

proc registerFrom(conn: Connection) =
  conn.registerCopyFrom("lines_from", linesReader())

proc expectOperationError(action: proc(), expected: string) =
  var msg = ""
  try:
    action()
  except OperationError as e:
    msg = e.msg
  check expected in msg

var tempFiles: seq[string]

proc tempFile(name: string): string =
  result = getTempDir() / ("nimdrake_copy_" & name & "_" &
    $getCurrentProcessId() & ".txt")
  removeFile(result)
  tempFiles.add result

# ---------------------------------------------------------------------------
# Tests
# ---------------------------------------------------------------------------

test "COPY TO and COPY FROM round-trip over 5000 rows with NULLs":
  let path = tempFile("roundtrip")
  block:
    let conn = newDatabase().connect()
    registerBoth(conn)
    conn.execute("""
      CREATE TABLE src AS
      SELECT i AS id,
             CASE WHEN i % 5 = 0 THEN NULL
                  WHEN i % 7 = 0 THEN ''
                  ELSE 'name_' || i END AS name
      FROM range(1, 5201) AS t(i)
    """)
    conn.execute("COPY src TO '" & path & "' (FORMAT lines, sep 'pipe')")

    check readFile(path).len > 0
    check readFile(path).splitLines()[0] == "1|name_1"
    # 5201 is exclusive, so ids 5, 10, ... are NULL.
    let firstChunk = readFile(path).splitLines()[4]
    check firstChunk == "5|\\N"

    conn.execute("CREATE TABLE dst (id BIGINT, name VARCHAR)")
    conn.execute("COPY dst FROM '" & path & "' (FORMAT lines, sep 'pipe')")
    let diff = conn.value(int64, """
      SELECT (SELECT count(*) FROM (
          (SELECT * FROM src EXCEPT ALL SELECT * FROM dst)
          UNION ALL
          (SELECT * FROM dst EXCEPT ALL SELECT * FROM src)))::BIGINT
    """)
    check diff == 0
    check conn.value(int64, "SELECT count(*) FROM dst") == 5200
    check conn.value(
      int64, "SELECT count(*) FROM dst WHERE id IS NULL OR name IS NULL") == 1040
  GC_fullCollect()

test "empty table round-trips through an empty file":
  let path = tempFile("empty")
  block:
    let conn = newDatabase().connect()
    registerLines(conn)
    registerFrom(conn)
    conn.execute("CREATE TABLE src (id BIGINT, name VARCHAR)")
    conn.execute("COPY src TO '" & path & "' (FORMAT lines, sep 'comma')")
    check readFile(path) == ""
    conn.execute("CREATE TABLE dst (id BIGINT, name VARCHAR)")
    conn.execute("COPY dst FROM '" & path & "' (FORMAT lines_from, sep 'comma')")
    check conn.value(int64, "SELECT count(*) FROM dst") == 0
  GC_fullCollect()

test "default comma separator":
  let path = tempFile("comma")
  block:
    let conn = newDatabase().connect()
    registerLines(conn)
    registerFrom(conn)
    conn.execute("CREATE TABLE src AS SELECT 7::BIGINT AS id, 'ab' AS name")
    conn.execute("COPY src TO '" & path & "' (FORMAT lines)")
    check readFile(path) == "7,ab\n"
    conn.execute("CREATE TABLE dst (id BIGINT, name VARCHAR)")
    conn.execute("COPY dst FROM '" & path & "' (FORMAT lines_from)")
    check conn.value(string, "SELECT name FROM dst") == "ab"
  GC_fullCollect()

test "unknown option value fails in open and the connection stays usable":
  let path = tempFile("unknown_opt")
  block:
    let conn = newDatabase().connect()
    registerLines(conn)
    registerFrom(conn)
    conn.execute("CREATE TABLE src (id BIGINT, name VARCHAR)")
    expectOperationError(proc() =
      conn.execute("COPY src TO '" & path & "' (FORMAT lines, sep 'colon')"),
      "unknown sep value: colon")
    check conn.value(int64, "SELECT 42::BIGINT") == 42

    conn.execute("CREATE TABLE dst (id BIGINT, name VARCHAR)")
    expectOperationError(proc() =
      conn.execute("COPY dst FROM '" & path & "' (FORMAT lines_from, sep 'colon')"),
      "unknown sep value: colon")
    check conn.value(int64, "SELECT 43::BIGINT") == 43
  GC_fullCollect()

test "exception in open reports OperationError and connection stays usable":
  let path = tempFile("open_boom")
  block:
    let conn = newDatabase().connect()
    conn.registerCopyTo("openboom", openBoom, noopWrite, noopClose)
    expectOperationError(proc() =
      conn.execute("COPY (SELECT 1::BIGINT AS id, 'x' AS name) TO '" &
        path & "' (FORMAT openboom)"),
      "open boom")
    check conn.value(int64, "SELECT 1::BIGINT") == 1
  GC_fullCollect()

test "exception in write reports OperationError and connection stays usable":
  let path = tempFile("write_boom")
  block:
    let conn = newDatabase().connect()
    conn.registerCopyTo("writeboom", openLines, writeBoom, noopClose)
    expectOperationError(proc() =
      conn.execute("COPY (SELECT 1::BIGINT AS id, 'x' AS name) TO '" &
        path & "' (FORMAT writeboom, sep 'comma')"),
      "write boom")
    check conn.value(int64, "SELECT 2::BIGINT") == 2
  GC_fullCollect()

test "exception in close reports OperationError and connection stays usable":
  let path = tempFile("close_boom")
  block:
    let conn = newDatabase().connect()
    conn.registerCopyTo("closeboom", openLines, writeLines, closeBoom)
    expectOperationError(proc() =
      conn.execute("COPY (SELECT 1::BIGINT AS id, 'x' AS name) TO '" &
        path & "' (FORMAT closeboom, sep 'comma')"),
      "close boom")
    check conn.value(int64, "SELECT 3::BIGINT") == 3
  GC_fullCollect()

test "copy registrations are released when the connection closes":
  let path = tempFile("leak")
  block:
    let conn = newDatabase().connect()
    registerLines(conn)
    conn.execute("COPY (SELECT 1::BIGINT AS id, 'x' AS name) TO '" &
      path & "' (FORMAT lines, sep 'pipe')")
  GC_fullCollect()

for path in tempFiles:
  removeFile(path)
