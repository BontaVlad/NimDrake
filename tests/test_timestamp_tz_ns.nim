import std/[hashes, strutils, times]
import unittest2
import ../src/nimdrake

# TIMESTAMPTZ_NS exists since DuckDB 2.0. On 1.x only the errors are tested.
let onDuckDb1 = ($duckdb_library_version()).startsWith("v1.")

proc zoned(unix: int64, nanos: int): ZonedTime =
  ZonedTime(time: initTime(unix, nanos), utcOffset: 0, isDst: false)

proc nv(z: ZonedTime): NimValue =
  NimValue(kind: nvTimestampTzNs, timestampTzNsVal: z)

let
  moment = zoned(1_705_314_600, 123_456_789) # 2024-01-15 10:30:00.123456789
  beforeEpoch = zoned(-1, 999_999_999)       # 1969-12-31 23:59:59.999999999

suite "TIMESTAMPTZ_NS: codec":
  test "encoding and decoding are exact over the whole range":
    for raw in [0'i64, 1, -1, 999_999_999, -999_999_999, 1_000_000_000,
                -1_000_000_000, -1_000_000_001, high(int64), -high(int64)]:
      check toDuckTimestampTzNs(fromDuckTimestampTzNs(raw)) == raw

  test "a time that 64-bit nanoseconds cannot hold raises":
    for z in [zoned(9_223_372_036, 854_775_808), zoned(9_223_372_037, 0),
              zoned(-9_223_372_037, 145_224_191), zoned(-9_223_372_038, 0),
              zoned(high(int64), 0), zoned(low(int64), 0)]:
      expect ValueError:
        discard toDuckTimestampTzNs(z)

  test "values compare and hash by content":
    check nv(moment) == nv(moment)
    check nv(moment) != nv(beforeEpoch)
    check hash(nv(moment)) == hash(nv(moment))

suite "TIMESTAMPTZ_NS: DuckDB 1.x":
  test "creating a type or a value raises a clear error":
    if not onDuckDb1:
      skip()
    else:
      for attempt in 0 .. 1:
        var msg = ""
        try:
          if attempt == 0: discard newLogicalType(DuckType.TimestampTzNs)
          else: discard toDuckValue(nv(moment))
        except OperationError as e:
          msg = e.msg
        check "TIMESTAMPTZ_NS needs DuckDB 2.0" in msg

suite "TIMESTAMPTZ_NS: DuckDB 2.x":
  test "reading keeps nanoseconds, the UTC instant and NULL":
    if onDuckDb1:
      skip()
    else:
      let r = newDatabase().connect().execute("""
        SELECT * FROM (VALUES
          (TIMESTAMPTZ_NS '2024-01-15 12:30:00.123456789+02'),
          (TIMESTAMPTZ_NS '1969-12-31 23:59:59.999999999+00'),
          (NULL)) t(v)""")
      check r.column(0).kind == DuckType.TimestampTzNs
      for chunk in r:
        let v = chunk.bindAs(0, DuckType.TimestampTzNs)
        check v[0] == moment
        check v[1] == beforeEpoch
        check chunk.vector(0).toNimValue(0) == nv(moment)
        check chunk.vector(0).toNimValue(2).kind == nvNull

  test "text matches DuckDB":
    if onDuckDb1:
      skip()
    else:
      let con = newDatabase().connect()
      discard con.execute("SET TimeZone='UTC'")
      for text in ["2024-01-15 10:30:00.123456789+00", "2024-01-15 10:30:00+00",
                   "2024-01-15 10:30:00.5+02", "1969-12-31 23:59:59.999999999+00",
                   "infinity", "-infinity"]:
        let expr = "'" & text & "'::TIMESTAMPTZ_NS"
        for chunk in con.execute(
            "SELECT " & expr & ", (" & expr & ")::VARCHAR, [" & expr & "]"):
          let want = chunk.bindAs(1, DuckType.Varchar)[0]
          check $chunk.vector(0).toNimValue(0) == want
          check $chunk.vector(2).toNimValue(0) == "[" & want & "]"

  test "bound values, alone and in a list, arrive unchanged":
    if onDuckDb1:
      skip()
    else:
      let con = newDatabase().connect()
      let one = con.newStatement(
        "SELECT typeof(?) = typeof(NULL::TIMESTAMPTZ_NS), epoch_ns(?)")
      check one.bindVal(1, nv(beforeEpoch)) == DuckDBSuccess
      check one.bindVal(2, nv(moment)) == DuckDBSuccess
      for chunk in con.executeStreaming(one):
        check chunk.bindAs(0, DuckType.Boolean)[0]
        check chunk.bindAs(1, DuckType.BigInt)[0] == 1_705_314_600_123_456_789
      let list = NimValue(kind: nvList, listVal: @[nv(moment), nv(beforeEpoch)])
      let many = con.newStatement("SELECT ?")
      check many.bindVal(1, list) == DuckDBSuccess
      for chunk in con.executeStreaming(many):
        check chunk.vector(0).toNimValue(0) == list

  test "rows and chunks written to a table read back unchanged":
    if onDuckDb1:
      skip()
    else:
      let con = newDatabase().connect()
      discard con.execute("CREATE TABLE t (v TIMESTAMPTZ_NS)")
      con.appendRows("t", @[@[nv(moment)], @[NimValue(kind: nvNull)]])
      block:
        var appender = con.newAppender("t")
        var builder = appender.newChunkBuilder()
        builder.append[:DuckType.TimestampTzNs](0, beforeEpoch)
        appender.append(builder.finish())
        appender.close()
      var got: seq[NimValue]
      for chunk in con.execute("SELECT v FROM t ORDER BY rowid"):
        for i in 0 ..< chunk.len:
          got.add chunk.vector(0).toNimValue(i)
      check got == @[nv(moment), NimValue(kind: nvNull), nv(beforeEpoch)]
