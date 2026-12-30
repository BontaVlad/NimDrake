import std/[json, strutils]
import unittest2
import ../src/nimdrake

suite "show":
  test "show matches $ and honors maxRows":
    let con = newDatabase().connect()
    let r = con.execute("""
      SELECT i, 'v' || i AS label FROM range(1, 6) AS t(i) ORDER BY i
    """)
    check r.show() == $r
    let limited = r.show(maxRows = 2)
    check "v1" in limited
    check "v2" in limited
    check "v3" notin limited
    let noneShown = r.show(maxRows = 0)
    check "label" in noneShown
    check "v1" notin noneShown

  test "show renders empty results as empty string":
    let con = newDatabase().connect()
    let r = con.execute("SELECT 1 AS a WHERE false")
    check "a" in r.show()

suite "toJson":
  test "encodes scalars, null, and multiple rows":
    let con = newDatabase().connect()
    let r = con.execute("""
      SELECT 1::BIGINT AS id, 2.5::DOUBLE AS ratio, 'hi' AS name,
             true AS ok, NULL::INTEGER AS missing
      UNION ALL
      SELECT 2, -1.25, 'there', false, 7
      ORDER BY id
    """)
    let node = r.toJson()
    check node.kind == JArray
    check node.len == 2
    check node[0]["id"].getBiggestInt == 1
    check node[0]["ratio"].getFloat == 2.5
    check node[0]["name"].getStr == "hi"
    check node[0]["ok"].getBool == true
    check node[0]["missing"].kind == JNull
    check node[1]["name"].getStr == "there"
    check node[1]["ok"].getBool == false
    check node[1]["missing"].getInt == 7
    check r.toJsonString() == $node

  test "encodes nested lists, structs, and maps":
    let con = newDatabase().connect()
    let r = con.execute("""
      SELECT [1, 2, 3] AS xs,
             {'a': 1, 'b': 'x'} AS s,
             MAP {'k': 2, 'j': 3} AS m,
             [1, NULL, 3] AS holes
    """)
    let row = r.toJson()[0]
    check row["xs"] == %*[1, 2, 3]
    check row["s"]["a"].getInt == 1
    check row["s"]["b"].getStr == "x"
    check row["m"]["k"].getInt == 2
    check row["m"]["j"].getInt == 3
    check row["holes"][0].getInt == 1
    check row["holes"][1].kind == JNull
    check row["holes"][2].getInt == 3
    check r.toJsonString() == $r.toJson()

  test "encodes temporal, decimal, and uuid as strings":
    let con = newDatabase().connect()
    let r = con.execute("""
      SELECT DATE '2024-01-15' AS d,
             TIME '10:30:00' AS t,
             TIMESTAMP '2024-01-15 10:30:00' AS ts,
             12.35::DECIMAL(10, 2) AS amount,
             '0f8fad5b-d9cb-469f-a165-70867728950e'::UUID AS id
    """)
    let row = r.toJson()[0]
    check row["d"].getStr == "2024-01-15"
    check row["t"].getStr == "10:30:00"
    check row["ts"].getStr == "2024-01-15 10:30:00"
    check row["amount"].getStr == "12.35"
    check row["id"].getStr == "0f8fad5b-d9cb-469f-a165-70867728950e"
    check r.toJsonString() == $r.toJson()

  test "empty result is an empty JSON array":
    let con = newDatabase().connect()
    let r = con.execute("SELECT 1 AS a WHERE false")
    check r.toJson() == parseJson("[]")
    check r.toJsonString() == "[]"

suite "toJsonString":
  proc hasType(typeName: string): bool =
    let con = newDatabase().connect()
    try:
      discard con.execute("SELECT NULL::" & typeName)
      result = true
    except OperationError:
      result = false

  test "matches $toJson() for all scalar kinds and integer widths":
    let con = newDatabase().connect()
    let r = con.execute("""
      SELECT true AS b, 127::TINYINT AS i8, 32767::SMALLINT AS i16,
             2147483647::INTEGER AS i32, 9223372036854775807::BIGINT AS i64,
             255::UTINYINT AS u8, 65535::USMALLINT AS u16,
             4294967295::UINTEGER AS u32, 18446744073709551615::UBIGINT AS u64,
             9223372036854775807::HUGEINT AS h_fit,
             18446744073709551615::UHUGEINT AS uh_fit,
             NULL::BIGINT AS nul, 1.5::FLOAT AS f32, -2.25::DOUBLE AS f64
      UNION ALL
      SELECT false, -128, -32768, -2147483648, -9223372036854775808,
             0, 0, 0, 0,
             9223372036854775808::HUGEINT,
             18446744073709551616::UHUGEINT,
             NULL, 0::FLOAT, 0::DOUBLE
    """)
    check r.toJsonString() == $r.toJson()

  test "matches $toJson() for escaping, control characters and column names":
    let con = newDatabase().connect()
    let r = con.execute("""
      SELECT
        'plain' AS a,
        'has "quote" and \ escape' AS "q""k",
        'line' || chr(10) || 'tab' || chr(9) || 'cr' || chr(13) ||
          chr(8) || chr(12) || chr(11) || chr(1) || chr(7) ||
          chr(14) || chr(27) || chr(31) AS ctrl,
        'héllo — 😀' AS utf8,
        '' AS empty,
        NULL::VARCHAR AS missing
    """)
    check r.toJsonString() == $r.toJson()
    check r.toJsonString() ==
      "[{\"a\":\"plain\",\"q\\\"k\":\"has \\\"quote\\\" and \\\\ escape\"," &
      "\"ctrl\":\"line\\ntab\\tcr\\r\\b\\f\\u000b\\u0001\\u0007\\u000E" &
      "\\u001B\\u001F\",\"utf8\":\"héllo — 😀\",\"empty\":\"\",\"missing\":null}]"

  test "matches $toJson() for nested values with special characters":
    let con = newDatabase().connect()
    let r = con.execute("""
      SELECT [1, NULL, 3] AS xs,
             ['a"b', 'c\d', 'e' || chr(10) || 'f'] AS ss,
             {'a': 1, 'b': 'x'} AS st,
             MAP {'k"1': 2, 'j': 3} AS m,
             MAP {1: 'one', 2: 'two'} AS mi
    """)
    check r.toJsonString() == $r.toJson()

  test "matches $toJson() for temporal, decimal and uuid values":
    let con = newDatabase().connect()
    let r = con.execute("""
      SELECT DATE '2024-01-15' AS d,
             TIME '10:30:00' AS t,
             TIMESTAMP '2024-01-15 10:30:00' AS ts,
             TIMESTAMPTZ '2024-01-15 10:30:00+00' AS tstz,
             INTERVAL '1 day 2 hours' AS iv,
             -1234567890123.45::DECIMAL(15, 2) AS amount,
             '0f8fad5b-d9cb-469f-a165-70867728950e'::UUID AS id
      UNION ALL
      SELECT NULL, NULL, NULL, NULL, NULL, NULL, NULL
    """)
    check r.toJsonString() == $r.toJson()

  test "matches $toJson() for BIT, BIGNUM, GEOMETRY and VARIANT":
    var missing: seq[string]
    for t in ["BIT", "BIGNUM", "GEOMETRY", "VARIANT"]:
      if not hasType(t):
        missing.add t
    if missing.len > 0:
      echo "SKIP newer-types JSON: DuckDB " & $duckdb_library_version() &
        " lacks " & missing.join(", ")
      skip()
    let con = newDatabase().connect()
    let r = con.execute("""
      SELECT '101'::BIT AS bit, ['101'::BIT, NULL::BIT, '0'::BIT] AS bits,
             '0'::BIGNUM AS bn0, '-123456789012345678901234567890'::BIGNUM AS bn,
             'POINT (1 2)'::GEOMETRY AS geom, 1::VARIANT AS var,
             NULL::BIT AS nbit, NULL::BIGNUM AS nbn,
             NULL::GEOMETRY AS ngeom, NULL::VARIANT AS nvar
    """)
    check r.toJsonString() == $r.toJson()

  test "matches $toJson() for unknown future column kinds":
    let chunk = newDataChunk(@[newColumn("x", newLogicalType(DuckType.Integer))])
    chunk.setSize(1)
    var w = chunk.bindAs(0, DuckType.Integer)
    w[0] = 7'i32
    chunk.meta.columns[0].kind = DuckType.Any
    let q = QResult[Materialized](meta: chunk.meta, chunks: @[chunk], rlen: 1)
    check q.toJsonString() == $q.toJson()
    check q.toJsonString() == "[{\"x\":\"<Any>\"}]"

  test "matches $toJson() across multiple chunks":
    let con = newDatabase().connect()
    let r = con.execute("""
      SELECT i::BIGINT AS i, 'v' || i AS s,
             (i * 100 + 7)::DECIMAL(12, 2) AS d
      FROM range(1, 5000) AS t(i) ORDER BY i
    """)
    check r.chunks.len > 1
    check r.toJsonString() == $r.toJson()

suite "toCsv":
  test "quotes per RFC 4180 and renders NULL as an empty field":
    let con = newDatabase().connect()
    let r = con.execute("""
      SELECT * FROM (VALUES
        (1, 'plain'),
        (2, 'has,comma'),
        (3, 'has "quote"'),
        (4, 'line' || chr(10) || 'break'),
        (5, NULL)
      ) AS t(id, text)
      ORDER BY id
    """)
    check r.toCsv() ==
      "id,text\n" &
      "1,plain\n" &
      "2,\"has,comma\"\n" &
      "3,\"has \"\"quote\"\"\"\n" &
      "4,\"line\nbreak\"\n" &
      "5,\n"

  test "header can be omitted and separator chosen":
    let con = newDatabase().connect()
    let r = con.execute("""
      SELECT * FROM (VALUES (1, 'a;b'), (2, 'c,d')) AS t(id, text)
      ORDER BY id
    """)
    check r.toCsv(header = false) == "1,a;b\n2,\"c,d\"\n"
    check r.toCsv(sep = ';') == "id;text\n1;\"a;b\"\n2;c,d\n"

  test "quotes column names that need it and handles empty results":
    let con = newDatabase().connect()
    let r = con.execute("SELECT 1 AS \"a,b\"")
    check r.toCsv() == "\"a,b\"\n1\n"
    check r.toCsv(header = false) == "1\n"
    let empty = con.execute("SELECT 1 AS a WHERE false")
    check empty.toCsv() == "a\n"
    check empty.toCsv(header = false) == ""

# Reference: the previous toCsv algorithm (per-cell strings), kept here so the
# direct-write toCsv is checked byte for byte against it.
proc refCsvField(field: string, sep: char): string =
  var needsQuote = false
  for ch in field:
    if ch == sep or ch == '"' or ch == '\n' or ch == '\r':
      needsQuote = true
      break
  if not needsQuote:
    return field
  result = "\""
  for ch in field:
    if ch == '"': result.add "\"\"" else: result.add ch
  result.add '"'

proc refCsvCell(cv: ColumnView, i: int): string =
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

proc refToCsv(q: QResult[Materialized], header = true, sep = ','): string =
  let ncols = q.columnCount
  if ncols == 0:
    return ""
  if header:
    for ci in 0 ..< ncols:
      if ci > 0: result.add sep
      result.add refCsvField(q.meta.columns[ci].name, sep)
    result.add '\n'
  for chunk in q:
    for ri in 0 ..< chunk.len:
      for ci in 0 ..< ncols:
        if ci > 0: result.add sep
        result.add refCsvField(refCsvCell(chunk.vector(ci), ri), sep)
      result.add '\n'

suite "toCsv direct writer":
  test "byte-identical to the per-cell reference, all scalar kinds, 3 seps":
    let con = newDatabase().connect()
    let r = con.execute("""
      SELECT i::BOOLEAN AS b, (i % 128 - 64)::TINYINT AS i8,
             (i * 7 - 9000)::SMALLINT AS i16, (i * 100003 - 7)::INTEGER AS i32,
             (i * 1000000007 - 3)::BIGINT AS i64, (i % 256)::UTINYINT AS u8,
             (i * 3)::USMALLINT AS u16, (i * 70001)::UINTEGER AS u32,
             (18446744073709551615 - i)::UBIGINT AS u64,
             (i / 7)::FLOAT AS f32, (i / 3 - 100)::DOUBLE AS f64,
             (i::HUGEINT * -123456789012345678) AS h,
             (i * 12.5 - 3)::DECIMAL(9,2) AS d9, (i * -0.001)::DECIMAL(38,10) AS d38,
             CASE i % 9
               WHEN 0 THEN 'plain' WHEN 1 THEN 'has,comma' WHEN 2 THEN 'has;semi'
               WHEN 3 THEN 'quote"inside"' WHEN 4 THEN 'line' || chr(10) || 'break'
               WHEN 5 THEN 'cr' || chr(13) || 'x' WHEN 6 THEN 'ünïcødé ✓'
               WHEN 7 THEN '' ELSE 'a.b.c' END AS s,
             CASE WHEN i % 5 = 0 THEN NULL ELSE i END AS n,
             CASE WHEN i % 4 = 0 THEN NULL ELSE 'v' || i END AS ns,
             DATE '2024-01-01' + (i % 400)::INTEGER AS dt,
             TIMESTAMP '2024-01-01 00:00:00' + to_seconds(i * 37) AS ts,
             gen_random_uuid() IS NOT NULL AS ok, [i, i + 1] AS lst
      FROM range(5000) t(i)""")
    for sep in [',', ';', '\t', '.']:
      check r.toCsv(sep = sep) == refToCsv(r, sep = sep)
      check r.toCsv(header = false, sep = sep) == refToCsv(r, header = false, sep = sep)
