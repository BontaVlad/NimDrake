import std/[json, strutils, times]
import unittest2
import ../src/nimdrake

proc hasType(typeName: string): bool =
  let con = newDatabase().connect()
  try:
    discard con.execute("SELECT NULL::" & typeName)
    result = true
  except OperationError:
    result = false

let
  hasBit = hasType("BIT")
  hasTimeNs = hasType("TIME_NS")
  hasBignum = hasType("BIGNUM")
  hasGeometry = hasType("GEOMETRY")
  hasVariant = hasType("VARIANT")

let point12Wkb = @[0x01'u8, 0x01, 0x00, 0x00, 0x00,          # little-endian WKB point
  0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xF0, 0x3F,          # x = 1.0
  0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x40]          # y = 2.0

proc hexOf(bytes: openArray[uint8]): string =
  const digits = "0123456789abcdef"
  for b in bytes:
    result.add digits[int(b shr 4)]
    result.add digits[int(b and 0x0f)]

suite "BIT":
  test "decodes 101, a 9-bit value, a list and NULL":
    if not hasBit:
      echo "SKIP BIT: DuckDB " & $duckdb_library_version() & " has no BIT type"
      skip()
    let con = newDatabase().connect()
    let r = con.execute("""
      SELECT '101'::BIT AS b,
             '110101011'::BIT AS long_b,
             ['101'::BIT, NULL::BIT, '0'::BIT] AS bits,
             NULL::BIT AS n
    """)
    for chunk in r:
      check chunk.vector(0).kind == DuckType.Bit
      let b = chunk.vector(0).toNimValue(0)
      check b.kind == nvString
      check b.strVal == "101"
      check chunk.bindAs(0, DuckType.Bit)[0] == "101"
      check chunk.vector(0).toNimValues()[0].strVal == "101"
      let longB = chunk.vector(1).toNimValue(0)
      check longB.kind == nvString
      check longB.strVal == "110101011"
      check chunk.bindAs(1, DuckType.Bit)[0] == "110101011"
      let bits = chunk.vector(2).toNimValue(0)
      check bits.kind == nvList
      check bits.listVal.len == 3
      check bits.listVal[0].kind == nvString
      check bits.listVal[0].strVal == "101"
      check bits.listVal[1].kind == nvNull
      check bits.listVal[2].kind == nvString
      check bits.listVal[2].strVal == "0"
      check chunk.vector(3).toNimValue(0).kind == nvNull

suite "TIME_NS":
  test "keeps all 9 nanosecond digits and NULL":
    if not hasTimeNs:
      echo "SKIP TIME_NS: DuckDB " & $duckdb_library_version() & " has no TIME_NS type"
      skip()
    let con = newDatabase().connect()
    let r = con.execute("""
      SELECT '12:34:56.123456789'::TIME_NS AS t,
             '01:02:03.000000004'::TIME_NS AS sub_micro,
             '10:30:00'::TIME_NS AS whole,
             NULL::TIME_NS AS n
    """)
    for chunk in r:
      check chunk.vector(0).kind == DuckType.TimeNs
      let t = chunk.vector(0).toNimValue(0)
      check t.kind == nvTime
      check $t == "12:34:56.123456789"
      check t.timeVal.nanosecond == 123_456_789
      check toDuckTimeNs(t.timeVal) == 45_296_123_456_789'i64
      check chunk.bindAs(0, DuckType.TimeNs)[0] == t.timeVal
      check chunk.vector(0).toNimValues()[0] == t
      check $chunk.vector(1).toNimValue(0) == "01:02:03.000000004"
      check chunk.vector(1).toNimValue(0).timeVal.nanosecond == 4
      check $chunk.vector(2).toNimValue(0) == "10:30:00"
      check chunk.vector(3).toNimValue(0).kind == nvNull

suite "BIGNUM":
  test "keeps exact decimal digits for zero, negatives and 45-digit values":
    if not hasBignum:
      echo "SKIP BIGNUM: DuckDB " & $duckdb_library_version() & " has no BIGNUM type"
      skip()
    const big = "123456789012345678901234567890123456789012345"
    let con = newDatabase().connect()
    let r = con.execute(
      "SELECT '0'::BIGNUM AS z, '-123'::BIGNUM AS neg, '" & big &
      "'::BIGNUM AS pos_big, '-" & big & "'::BIGNUM AS neg_big, " &
      "NULL::BIGNUM AS n")
    for chunk in r:
      check chunk.vector(0).kind == DuckType.Bignum
      let z = chunk.vector(0).toNimValue(0)
      check z.kind == nvString
      check z.strVal == "0"
      check chunk.bindAs(0, DuckType.Bignum)[0] == "0"
      check chunk.vector(0).toNimValues()[0].strVal == "0"
      check chunk.vector(1).toNimValue(0).strVal == "-123"
      check chunk.vector(2).toNimValue(0).strVal == big
      check chunk.vector(3).toNimValue(0).strVal == "-" & big
      check chunk.vector(4).toNimValue(0).kind == nvNull

suite "GEOMETRY":
  test "exposes the stored WKB bytes as a blob and NULL":
    if not hasGeometry:
      echo "SKIP GEOMETRY: DuckDB " & $duckdb_library_version() & " has no GEOMETRY type"
      skip()
    let con = newDatabase().connect()
    let r = con.execute("SELECT 'POINT (1 2)'::GEOMETRY AS g, NULL::GEOMETRY AS n")
    for chunk in r:
      check chunk.vector(0).kind == DuckType.Geometry
      let g = chunk.vector(0).toNimValue(0)
      check g.kind == nvBlob
      check g.blobVal == point12Wkb
      check chunk.bindAs(0, DuckType.Geometry)[0] == point12Wkb
      check chunk.vector(0).toNimValues()[0].blobVal == point12Wkb
      check chunk.vector(1).toNimValue(0).kind == nvNull

suite "VARIANT":
  test "holds a cast-to-JSON-or-VARCHAR placeholder and NULL":
    if not hasVariant:
      echo "SKIP VARIANT: DuckDB " & $duckdb_library_version() & " has no VARIANT type"
      skip()
    let con = newDatabase().connect()
    let r = con.execute("""
      SELECT 1::VARIANT AS v, '{"a":1}'::JSON::VARIANT AS j, NULL::VARIANT AS n
    """)
    for chunk in r:
      check chunk.vector(0).kind == DuckType.Variant
      let v = chunk.vector(0).toNimValue(0)
      check v.kind == nvString
      check v.strVal == variantPlaceholder
      check "cast to JSON or VARCHAR in SQL" in v.strVal
      check chunk.vector(0).toNimValues()[0].strVal == variantPlaceholder
      check chunk.vector(1).toNimValue(0).strVal == variantPlaceholder
      check chunk.vector(2).toNimValue(0).kind == nvNull

suite "Newer types — display, JSON and CSV":
  test "a result with all five types exports without raising":
    var missing: seq[string]
    if not hasBit: missing.add "BIT"
    if not hasTimeNs: missing.add "TIME_NS"
    if not hasBignum: missing.add "BIGNUM"
    if not hasGeometry: missing.add "GEOMETRY"
    if not hasVariant: missing.add "VARIANT"
    if missing.len > 0:
      echo "SKIP newer-types export: DuckDB " & $duckdb_library_version() &
        " lacks " & missing.join(", ")
      skip()
    const big = "123456789012345678901234567890123456789012345"
    let geomText = "'\\x" & hexOf(point12Wkb) & "'"
    let con = newDatabase().connect()
    let r = con.execute(
      "SELECT '101'::BIT AS bit, ['101'::BIT, '0'::BIT] AS bit_list, " &
      "'12:34:56.123456789'::TIME_NS AS time_ns, '0'::BIGNUM AS bignum_zero, " &
      "'-" & big & "'::BIGNUM AS bignum_neg, 'POINT (1 2)'::GEOMETRY AS geom, " &
      "1::VARIANT AS variant, NULL::BIT AS null_bit, NULL::TIME_NS AS null_time, " &
      "NULL::BIGNUM AS null_bignum, NULL::GEOMETRY AS null_geom, " &
      "NULL::VARIANT AS null_variant")
    let chunk = r.chunks[0]
    check renderCell(chunk.vector(0), 0) == "101"
    check renderCell(chunk.vector(1), 0) == "['101', '0']"
    check renderCell(chunk.vector(2), 0) == "12:34:56.123456789"
    check renderCell(chunk.vector(3), 0) == "0"
    check renderCell(chunk.vector(4), 0) == "-" & big
    check renderCell(chunk.vector(5), 0) == geomText
    check renderCell(chunk.vector(6), 0) == variantPlaceholder
    for ci in 7 .. 11:
      check renderCell(chunk.vector(ci), 0) == "NULL"

    let table = $r
    check "101" in table
    check "['101', '0']" in table
    check "12:34:56.123456789" in table
    check ("-" & big) in table
    check geomText in table
    check variantPlaceholder in table

    let j = r.toJson()
    check j.len == 1
    let row = j[0]
    check row["bit"].getStr == "101"
    check row["bit_list"].len == 2
    check row["bit_list"][0].getStr == "101"
    check row["bit_list"][1].getStr == "0"
    check row["time_ns"].getStr == "12:34:56.123456789"
    check row["bignum_zero"].getStr == "0"
    check row["bignum_neg"].getStr == "-" & big
    check row["geom"].getStr == geomText
    check row["variant"].getStr == variantPlaceholder
    for key in ["null_bit", "null_time", "null_bignum", "null_geom", "null_variant"]:
      check row[key].kind == JNull

    let csvExpected = "101,\"['101', '0']\",12:34:56.123456789,0,-" & big &
      "," & geomText & "," & variantPlaceholder & ",,,,,"
    check r.toCsv() ==
      "bit,bit_list,time_ns,bignum_zero,bignum_neg,geom,variant," &
      "null_bit,null_time,null_bignum,null_geom,null_variant\n" &
      csvExpected & "\n"

suite "Unknown future types":
  test "display, JSON and CSV show <TYPE> while toNimValue raises":
    let chunk = newDataChunk(@[newColumn("x", newLogicalType(DuckType.Integer))])
    chunk.setSize(1)
    var w = chunk.bindAs(0, DuckType.Integer)
    w[0] = 7'i32
    chunk.meta.columns[0].kind = DuckType.Any
    let q = QResult[Materialized](meta: chunk.meta, chunks: @[chunk], rlen: 1)
    expect ValueError:
      discard chunk.vector(0).toNimValue(0)
    check renderCell(chunk.vector(0), 0) == "<Any>"
    check "<Any>" in $q
    let j = q.toJson()
    check j.len == 1
    check j[0]["x"].getStr == "<Any>"
    check q.toCsv() == "x\n<Any>\n"
