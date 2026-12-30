## Codec fast paths: DateTime civil fields, decimal mpdec construction, ZonedTime
## reads of TIMESTAMPTZ/TIMESTAMPTZ_NS, and TIMESTAMP_NS range checks.
import std/[math, options, strutils, times]
import unittest2
import nint128
import ../src/nimdrake

const
  NsPerSecond = 1_000_000_000'i64

proc isLeap(year: int): bool =
  year mod 4 == 0 and (year mod 100 != 0 or year mod 400 == 0)

proc daysInMonth(year, month: int): int =
  const lengths = [31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
  if month == 2 and isLeap(year): 29 else: lengths[month - 1]

proc mismatch(got, want: DateTime): string =
  ## Every DateTime field plus equality, so a fast-path field mistake names
  ## the first differing value.
  if got.year != want.year: return "year " & $got.year & " != " & $want.year
  if got.month != want.month: return "month " & $got.month & " != " & $want.month
  if got.monthday != want.monthday:
    return "monthday " & $got.monthday & " != " & $want.monthday
  if got.hour != want.hour: return "hour " & $got.hour & " != " & $want.hour
  if got.minute != want.minute:
    return "minute " & $got.minute & " != " & $want.minute
  if got.second != want.second:
    return "second " & $got.second & " != " & $want.second
  if got.nanosecond != want.nanosecond:
    return "nanosecond " & $got.nanosecond & " != " & $want.nanosecond
  if got.weekday != want.weekday:
    return "weekday " & $got.weekday & " != " & $want.weekday
  if got.yearday != want.yearday:
    return "yearday " & $got.yearday & " != " & $want.yearday
  if got.isDst != want.isDst:
    return "isDst " & $got.isDst & " != " & $want.isDst
  if got.utcOffset != want.utcOffset:
    return "utcOffset " & $got.utcOffset & " != " & $want.utcOffset
  if got.timezone != want.timezone:
    return "timezone " & $got.timezone & " != " & $want.timezone
  if not (got == want): return "== false despite matching fields"
  ""

proc refTimes(): seq[DateTime] =
  ## Reference values from std/times spanning years 1..9999, including leap
  ## days, year ends, pre-epoch negatives and sub-second boundaries.
  for i in 0 ..< 2200:
    let year = 1 + (i * 9998) div 2199
    let month = 1 + (i * 7) mod 12
    let day = 1 + (i * 11) mod daysInMonth(year, month)
    result.add dateTime(year, Month(month), day,
      (i * 13) mod 24, (i * 17) mod 60, (i * 19) mod 60,
      int((i.int64 * 1_000_003) mod 1_000_000_000), utc()) # int64: 32-bit int overflows

  const specials: seq[(int, int, int, int, int, int, int)] = @[
    (1, 1, 1, 0, 0, 0, 0),
    (1, 12, 31, 23, 59, 59, 999_999_999),
    (4, 2, 29, 0, 0, 0, 0),
    (400, 2, 29, 23, 59, 59, 999_999_999),
    (1677, 9, 21, 0, 12, 43, 145_224_193),
    (1900, 2, 28, 23, 59, 59, 999_999_999),
    (1900, 3, 1, 0, 0, 0, 0),
    (1969, 7, 20, 20, 17, 40, 123_456_789),
    (1969, 12, 31, 23, 59, 59, 0),
    (1969, 12, 31, 23, 59, 59, 1),
    (1969, 12, 31, 23, 59, 59, 999_999_999),
    (1970, 1, 1, 0, 0, 0, 1),
    (1999, 12, 31, 23, 59, 59, 999_999_999),
    (2000, 1, 1, 0, 0, 0, 0),
    (2000, 2, 29, 12, 0, 0, 500_000_000),
    (2000, 12, 31, 23, 59, 59, 999_999_999),
    (2024, 2, 29, 12, 34, 56, 123_456_789),
    (2262, 4, 11, 23, 47, 16, 854_775_807),
    (9996, 2, 29, 23, 59, 59, 999_999_999),
    (9999, 12, 31, 23, 59, 59, 999_999_999),
  ]
  for (year, month, day, hour, minute, second, ns) in specials:
    result.add dateTime(year, Month(month), day, hour, minute, second, ns,
                        utc())

proc atSeconds(dt: DateTime): DateTime =
  dateTime(dt.year, dt.month, dt.monthday, dt.hour, dt.minute, dt.second,
           0, utc())

proc atNanos(dt: DateTime, ns: int): DateTime =
  dateTime(dt.year, dt.month, dt.monthday, dt.hour, dt.minute, dt.second,
           ns, utc())

proc midnight(dt: DateTime): DateTime =
  dateTime(dt.year, dt.month, dt.monthday, 0, 0, 0, 0, utc())

suite "codec values — DateTime civil fast path":
  test "all fields and == match std/times across years 1..9999":
    let refs = refTimes()
    check refs.len >= 2000
    var checked = 0
    for refDt in refs:
      let rawTime = refDt.toTime
      let sec = rawTime.toUnix
      let ns = int(refDt.nanosecond)
      let micros = ns div 1_000
      let millis = ns div 1_000_000

      let gotMicros = DateTime(fromTimestamp(sec * 1_000_000 + micros.int64))
      check mismatch(gotMicros, atNanos(refDt, micros * 1_000)) == ""
      let gotMicros2 =
        DateTime(fromTimestamp(duckdb_timestamp(micros: sec * 1_000_000 + micros.int64)))
      check mismatch(gotMicros2, atNanos(refDt, micros * 1_000)) == ""

      let gotS = fromDuckTimestampS(sec)
      check mismatch(gotS, atSeconds(refDt)) == ""

      let gotMs = fromDuckTimestampMs(sec * 1_000 + millis.int64)
      check mismatch(gotMs, atNanos(refDt, millis * 1_000_000)) == ""

      let day = floorDiv(sec, 86_400'i64)
      let gotDate = fromDuckDate(day.int32)
      check mismatch(gotDate, midnight(refDt)) == ""
      let gotDatetime = fromDatetime(duckdb_date(days: day.int32))
      check mismatch(gotDatetime, midnight(refDt)) == ""

      if sec >= -9_223_372_036'i64 and
          (sec < 9_223_372_036'i64 or
           (sec == 9_223_372_036'i64 and ns <= 854_775_807)):
        let rawNs = sec * NsPerSecond + ns.int64
        let gotNs = fromDuckTimestampNs(rawNs)
        check mismatch(gotNs, refDt) == ""
      inc checked
    check checked == refs.len

  test "negative and leap-day interior values keep every component":
    # Explicit spot checks at dates whose fields differ from simple formula
    # grids: 1900 (century non-leap), 2000 (400-year leap), 1969-12-31.
    for refDt in [
        dateTime(1969, mDec, 31, 23, 59, 59, 999_999_999, utc()),
        dateTime(1900, mFeb, 28, 12, 0, 0, 0, utc()),
        dateTime(1900, mMar, 1, 0, 0, 0, 0, utc()),
        dateTime(2000, mFeb, 29, 0, 0, 0, 0, utc()),
        dateTime(2000, mMar, 1, 0, 0, 0, 0, utc()),
        dateTime(1, mJan, 1, 0, 0, 0, 0, utc())]:
      let sec = refDt.toTime.toUnix
      check mismatch(fromDuckTimestampS(sec), atSeconds(refDt)) == ""
      check mismatch(fromDuckTimestampMs(sec * 1_000 +
          int(refDt.nanosecond) div 1_000_000),
          atNanos(refDt, (int(refDt.nanosecond) div 1_000_000) * 1_000_000)) == ""
      if sec >= -9_223_372_036'i64 and
          (sec < 9_223_372_036'i64 or
           (sec == 9_223_372_036'i64 and
            int(refDt.nanosecond) <= 854_775_807)):
        check mismatch(fromDuckTimestampNs(sec * NsPerSecond +
            int(refDt.nanosecond).int64), refDt) == ""
      check mismatch(fromDuckDate(floorDiv(sec, 86_400'i64).int32),
                     midnight(refDt)) == ""

suite "codec values — decimal fast path":
  proc stringPath(raw: int64, scale: int8): string =
    $newDecimal(formatDuckDecimal(i128(raw), scale))

  test "scale 0..18 matches the string path including zero and trailing zeros":
    let raws = @[
      0'i64, 1, -1, 5, -5, 9, -9, 10, -10, 99, -99, 100, -100,
      1000, -1000, 1200, -1200, 12300, -12300, 123_456_789, -123_456_789,
      100_000_000_000_000_000, -100_000_000_000_000_000,
      999_999_999_999_999_999, -999_999_999_999_999_999,
      high(int64), low(int64),
    ]
    var buf: int64
    for scale in 0'i8 .. 18'i8:
      for raw in raws:
        buf = raw
        let got = $fromDuckDecimal(scale, 18'i8, addr buf, 0)
        check got == stringPath(raw, scale)

  test "narrower storage widths match the string path":
    var b16: int16
    var b32: int32
    for raw in [0'i16, 1, -1, 5, -5, 100, -100, 1200, -1200, 9999, -9999]:
      b16 = raw
      for scale in 0'i8 .. 4'i8:
        check $fromDuckDecimal(scale, 4'i8, addr b16, 0) ==
          stringPath(raw.int64, scale)
    for raw in [0'i32, 1, -1, 1200, -1200, 123_456, -123_456,
                999_999_999, -999_999_999]:
      b32 = raw
      for scale in 0'i8 .. 9'i8:
        check $fromDuckDecimal(scale, 9'i8, addr b32, 0) ==
          stringPath(raw.int64, scale)

suite "codec values — decimal encoding (mpdecimal fast path)":
  test "scale greater than the value's digits pads zeros":
    check toDuckDecimal(newDecimal("12.3"), 18'i8, 2'i8) == i128(1230)
    check toDuckDecimal(newDecimal("12.3"), 18'i8, 3'i8) == i128(12300)
    check toDuckDecimal(newDecimal("12"), 18'i8, 2'i8) == i128(1200)
    check toDuckDecimal(newDecimal("0.001"), 18'i8, 4'i8) == i128(10)
    check toDuckDecimal(newDecimal("0"), 18'i8, 2'i8) == i128(0)
    check toDuckDecimal(newDecimal("-0.0"), 18'i8, 2'i8) == i128(0)

  test "negative values round half-up on the magnitude":
    check toDuckDecimal(newDecimal("-12.345"), 18'i8, 2'i8) == i128(-1235)
    check toDuckDecimal(newDecimal("-12.344"), 18'i8, 2'i8) == i128(-1234)
    check toDuckDecimal(newDecimal("-0.005"), 18'i8, 2'i8) == i128(-1)
    check toDuckDecimal(newDecimal("-0.004"), 18'i8, 2'i8) == i128(0)
    check toDuckDecimal(newDecimal("-9.994"), 18'i8, 2'i8) == i128(-999)

  test "rounding carries across digits":
    check toDuckDecimal(newDecimal("9.995"), 18'i8, 2'i8) == i128(1000)
    check toDuckDecimal(newDecimal("-9.995"), 18'i8, 2'i8) == i128(-1000)
    check toDuckDecimal(newDecimal("99.995"), 18'i8, 2'i8) == i128(10000)
    check toDuckDecimal(newDecimal("0.995"), 18'i8, 2'i8) == i128(100)
    check toDuckDecimal(newDecimal("999999999999999.995"), 18'i8, 2'i8) ==
      i128("100000000000000000")

  test "values wider than 64 bits use the Int128 path":
    check toDuckDecimal(newDecimal("123456789012345678901234567890"),
      38'i8, 0'i8) == i128("123456789012345678901234567890")
    check toDuckDecimal(newDecimal("-123456789012345678901234567890"),
      38'i8, 0'i8) == -i128("123456789012345678901234567890")
    check toDuckDecimal(newDecimal("12345678901234567890.1234567890"),
      38'i8, 10'i8) == i128("123456789012345678901234567890")
    check toDuckDecimal(newDecimal("12345678901234567890.1234567890"),
      38'i8, 8'i8) == i128("1234567890123456789012345679")
    check toDuckDecimal(newDecimal("99999999999999999999999999999999999999"),
      38'i8, 0'i8) == i128("99999999999999999999999999999999999999")
    check toDuckDecimal(newDecimal("-99999999999999999999999999999999999999"),
      38'i8, 0'i8) == -i128("99999999999999999999999999999999999999")
    # Two-word coefficient rounded up across the word boundary.
    check toDuckDecimal(newDecimal("99999999999999999999.995"), 38'i8, 2'i8) ==
      i128("10000000000000000000000")

  test "non-finite values encode as zero":
    for s in ["NaN", "sNaN", "Inf", "-Inf"]:
      check toDuckDecimal(newDecimal(s), 18'i8, 2'i8) == i128(0)
      check toDuckDecimal(newDecimal(s), 38'i8, 0'i8) == i128(0)

  test "positive and negative exponents scale by 10^exp":
    check toDuckDecimal(newDecimal("1e3"), 18'i8, 0'i8) == i128(1000)
    check toDuckDecimal(newDecimal("1e3"), 18'i8, 2'i8) == i128(100000)
    check toDuckDecimal(newDecimal("1.5e2"), 18'i8, 0'i8) == i128(150)
    check toDuckDecimal(newDecimal("-2.5e1"), 18'i8, 1'i8) == i128(-250)
    check toDuckDecimal(newDecimal("5e-3"), 18'i8, 2'i8) == i128(1)
    check toDuckDecimal(newDecimal("4.9e-3"), 18'i8, 2'i8) == i128(0)
    check toDuckDecimal(newDecimal("1e-2"), 18'i8, 4'i8) == i128(100)
    # Large positive exponent: the old string path mistook mpdecimal's
    # scientific notation ("1E+30") for the digits 1, 3, 0 and returned 130.
    check toDuckDecimal(newDecimal("1e30"), 38'i8, 0'i8) ==
      i128("1000000000000000000000000000000")

suite "codec values — ZonedTime from TIMETZ/TIMESTAMPTZ":
  type
    ZonedRow = object
      z: ZonedTime

  proc sameZoned(a, b: ZonedTime): bool =
    a.time == b.time and a.utcOffset == b.utcOffset and a.isDst == b.isDst

  proc checkZoned(con: Connection, expr: string, kt: static DuckType,
                  expected: Option[ZonedTime] = none(ZonedTime)) =
    var raw = default(ZonedTime)
    var found = false
    for chunk in con.execute("SELECT " & expr):
      raw = chunk.vector(0).bindAs(kt)[0]
      found = true
    check found
    let viaValue = con.value(ZonedTime, "SELECT " & expr)
    check sameZoned(viaValue, raw)
    let rows = con.all(ZonedRow, "SELECT " & expr & " AS z")
    check rows.len == 1
    check sameZoned(rows[0].z, raw)
    let oneRow = con.one(ZonedRow, "SELECT " & expr & " AS z")
    check oneRow.isSome and sameZoned(oneRow.get.z, raw)
    if expected.isSome:
      check sameZoned(raw, expected.get)

  test "value and object fields accept TIMETZ and TIMESTAMPTZ":
    let con = newDatabase().connect()
    discard con.execute("SET TimeZone='UTC'")
    checkZoned(con, "TIMETZ '10:30:00+02'", DuckType.TimeTz)
    checkZoned(con, "TIMESTAMPTZ '2024-01-15 10:30:00+00'",
               DuckType.TimestampTz,
               some(ZonedTime(time: initTime(1_705_314_600, 0),
                              utcOffset: 0, isDst: false)))

  test "value and object fields accept TIMESTAMPTZ_NS when supported":
    if ($duckdb_library_version()).startsWith("v1."):
      skip()
    else:
      let con = newDatabase().connect()
      discard con.execute("SET TimeZone='UTC'")
      checkZoned(con, "TIMESTAMPTZ_NS '2024-01-15 10:30:00.123456789+00'",
                 DuckType.TimestampTzNs,
                 some(ZonedTime(time: initTime(1_705_314_600, 123_456_789),
                                utcOffset: 0, isDst: false)))

  test "other column kinds raise ValueError for ZonedTime reads":
    let con = newDatabase().connect()
    expect ValueError:
      discard con.value(ZonedTime, "SELECT 42")
    expect ValueError:
      discard con.all(ZonedRow, "SELECT 42 AS z")

suite "codec values — TIMESTAMP_NS range checks":
  test "representable values round-trip and out-of-range times raise":
    for raw in [0'i64, 1, -1, 999_999_999, -999_999_999, 1_000_000_000,
                -1_000_000_000, -1_000_000_001, high(int64), -high(int64)]:
      check toDuckTimestampNs(fromDuckTimestampNs(raw)) == raw
    check toDuckTimestampNs(fromDuckTimestampNs(high(int64))) == high(int64)
    expect ValueError:
      discard toDuckTimestampNs(fromDuckTimestampNs(low(int64)))
    for dt in [
        dateTime(1670, mJan, 1, zone = utc()),
        dateTime(1677, mSep, 20, 23, 59, 59, 999_999_999, utc()),
        dateTime(2300, mJan, 1, zone = utc()),
        dateTime(2262, mApr, 12, zone = utc())]:
      expect ValueError:
        discard toDuckTimestampNs(dt)
