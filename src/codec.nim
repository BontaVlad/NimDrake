## Timestamp, interval, integer, and decimal conversions between Nim values
## and the raw DuckDB FFI types from `ffi`.
##
## The naming convention is the whole story:
##
## - `toX` converts a **Nim** value → the raw **DuckDB** type that the FFI
##   functions in `ffi` accept (`Time` → `duckdb_time`, `Timestamp` →
##   `duckdb_timestamp`, `Uuid` → `duckdb_hugeint`, ...).
## - `fromX` converts the raw **DuckDB** type → a **Nim** value.
## - The `fromDuck*` / `toDuck*` family are the precision-specific
##   timestamp/time codecs: `fromDuckTimestampS/Ms/Ns` decode COUNT-based
##   timestamps at seconds/milliseconds/nanoseconds precision, and the `Tz`
##   variants carry an explicit UTC offset (a `ZonedTime`).
##
## Every conversion is component-wise and allocation-free where possible;
## high-level decimal conversion remains available, while raw decimal display
## uses the appendable formatter below.
##
## .. note:: These procs are the low level the `qresult` views build on. You
##   normally touch them only when writing your own encoders/decoders for
##   exotic columns.
##

import std/[times, math, endians]
import std/importutils
import nint128
export nint128
import ./compatibility/uuid4_compat
export uuid4_compat
import /[ffi, types]
import /compatibility/decimal_compat
export decimal_compat

# ---------------------------------------------------------------------------
# Int128 ↔ duckdb_hugeint
# ---------------------------------------------------------------------------

proc toHugeInt*(val: Int128): duckdb_hugeint {.inline.} =
  ## Reinterprets a signed 128-bit `Int128` as the DuckDB `duckdb_hugeint`.
  duckdb_hugeint(lower: val.lo, upper: val.hi)

proc fromHugeInt*(val: duckdb_hugeint): Int128 {.inline.} =
  ## Reinterprets a DuckDB `duckdb_hugeint` as a signed `Int128`.
  Int128(hi: val.upper, lo: val.lower)

# ---------------------------------------------------------------------------
# UInt128 ↔ duckdb_uhugeint
# ---------------------------------------------------------------------------

proc toUHugeInt*(val: UInt128): duckdb_uhugeint {.inline.} =
  ## Reinterprets an unsigned `UInt128` as the DuckDB `duckdb_uhugeint`.
  duckdb_uhugeint(lower: val.lo, upper: val.hi)

proc fromUHugeInt*(val: duckdb_uhugeint): UInt128 {.inline.} =
  ## Reinterprets a DuckDB `duckdb_uhugeint` as an unsigned `UInt128`.
  UInt128(hi: val.upper, lo: val.lower)

# ---------------------------------------------------------------------------
# Timestamp ↔ duckdb_timestamp
# ---------------------------------------------------------------------------

proc requireInitialized*(dt: DateTime, context: string) {.inline.} =
  ## Raises `ValueError` with `context` when `dt` is an uninitialized
  ## `DateTime` (for example a default-constructed `DateTime` or `Timestamp`
  ## field). `Timestamp` is a distinct `DateTime`, so pass `DateTime(val)` for
  ## it. Callers share this single `isInitialized` check across all write paths.
  ##
  ## Reads `monthZero` directly (`times.isInitialized` is not inlined across
  ## modules, so it would be a call per value on the write paths).
  privateAccess(DateTime)
  if dt.monthZero == 0:
    raise newException(ValueError, context)

template utcDateTimeInto(dst: untyped, seconds: int64,
                        nanosecond: NanosecondRange) =
  ## Shared body of `utcDateTime` and `fillUtcDateTime`. A template, so that
  ## `utcDateTime` assigns its own `result` directly: routing it through
  ## `fillUtcDateTime(result)` made the C code destroy and zero the
  ## destination a second time, which cost +26% on `type_timestamp`
  ## (measured; a `rep stos` took 38.8% of `readAt[Timestamp]`).
  ##
  ## Decodes `seconds` since the epoch plus `nanosecond` into a UTC `DateTime`,
  ## computing the civil fields directly instead of through `inZone`.
  ##
  ## On 32-bit targets raises `ValueError` beyond about year ±5,475,000:
  ## std/times computes dates with `era * 146097` (era = year div 400) in
  ## `int`, so the first `toTime`, `==` or `$` on such a `DateTime` would end
  ## in an uncatchable OverflowDefect. DuckDB reaches it with ±infinity of
  ## DATE and TIMESTAMP_MS, +infinity of TIMESTAMP_S, and the far end of
  ## DATE's range. 64-bit targets decode every DuckDB value.
  const SecondsPerDay = 86_400'i64
  let epochDay = floorDiv(seconds, SecondsPerDay)
  when sizeof(int) == 4:
    const maxEpochDay = 2_000_000_000'i64 # std/times overflows past ~2.147e9
    if epochDay > maxEpochDay or epochDay < -maxEpochDay:
      raise newException(ValueError, "date is not representable as a " &
        "DateTime with a 32-bit int (DuckDB ±infinity, or beyond about " &
        "year ±5,475,000)")
  when compiles((block:
      privateAccess(DateTime)
      var probe: DateTime
      probe.year = 1
      probe.monthZero = 1
      probe.monthdayZero = 1
      probe.hour = 0
      probe.minute = 0
      probe.second = 0
      probe.nanosecond = 0
      probe.weekday = dMon
      probe.yearday = 0
      probe.isDst = false
      probe.timezone = utc()
      probe.utcOffset = 0)):
    let sod = seconds - epochDay * SecondsPerDay
    let hour = int(sod div 3600)
    let minute = int((sod - hour.int64 * 3600) div 60)
    let second = int(sod - hour.int64 * 3600 - minute.int64 * 60)

    # Howard Hinnant's days-to-civil algorithm.
    let z = epochDay + 719468
    let era = floorDiv(z, 146097'i64)
    let doe = z - era * 146097
    let yoe = (doe - doe div 1460 + doe div 36524 - doe div 146096) div 365
    let y = yoe + era * 400
    let doy = doe - (365 * yoe + yoe div 4 - yoe div 100)
    let mp = (5 * doy + 2) div 153
    let day = int(doy - (153 * mp + 2) div 5 + 1)
    let month = int(mp + (if mp < 10: 3 else: -9))
    let year = int(y + (if month <= 2: 1 else: 0))
    let leap = year mod 4 == 0 and (year mod 100 != 0 or year mod 400 == 0)
    let yearday =
      if month <= 2: int(doy) - 306
      else: int(doy) + 59 + ord(leap)

    privateAccess(DateTime)
    dst = DateTime()
    dst.year = year
    dst.monthZero = month
    dst.monthdayZero = day
    dst.hour = hour
    dst.minute = minute
    dst.second = second
    dst.nanosecond = nanosecond
    dst.weekday = WeekDay(floorMod(epochDay + 3, 7'i64))
    dst.yearday = yearday
    dst.isDst = false
    dst.timezone = utc()
    dst.utcOffset = 0
  else:
    dst = initTime(seconds, nanosecond).utc

proc fillUtcDateTime(dst: var DateTime, seconds: int64,
                     nanosecond: NanosecondRange) {.inline.} =
  ## Decodes into an existing `DateTime` (row decoders write fields in place).
  utcDateTimeInto(dst, seconds, nanosecond)

proc utcDateTime(seconds: int64, nanosecond: NanosecondRange): DateTime {.inline.} =
  ## Decodes `seconds` since the epoch plus `nanosecond` into a UTC `DateTime`.
  utcDateTimeInto(result, seconds, nanosecond)

proc fromTimestamp*(val: int64): Timestamp {.inline.} =
  ## Decodes `val` microseconds since the Unix epoch into a `Timestamp`.
  let seconds = floorDiv(val, 1_000_000)
  let micros = floorMod(val, 1_000_000)
  Timestamp(utcDateTime(seconds, NanosecondRange(micros.int * 1_000)))

proc fromTimestamp*(val: duckdb_timestamp): Timestamp {.inline.} =
  ## Decodes a DuckDB `duckdb_timestamp` (microseconds since epoch) into a `Timestamp`.
  fromTimestamp(val.micros)

proc toTimestamp*(val: Timestamp): duckdb_timestamp {.inline.} =
  ## Encodes a `Timestamp` as `duckdb_timestamp` microseconds since the epoch.
  ## Raises `ValueError` for an uninitialized `Timestamp`.
  ##
  ## Computes the epoch day directly from the `DateTime` fields with Howard
  ## Hinnant's days-from-civil algorithm (the same one `std/times.toEpochDay`
  ## uses, `lib/pure/times.nim:490`), skipping `toTime`'s `Time` construction.
  # Read the DateTime fields through a pointer: `let dt = DateTime(val)` would
  # copy the object (and its `timezone` ref field) on every value.
  let p = cast[ptr DateTime](unsafeAddr val)
  privateAccess(DateTime)
  if p[].monthZero == 0:
    raise newException(ValueError,
      "cannot convert an uninitialized DateTime/Timestamp value to a timestamp")
  doAssert p[].monthdayZero != 0, "Uninitialized datetime"
  let m = p[].monthZero
  let d = p[].monthdayZero
  let origYear = p[].year
  # Same valid-date check as `std/times.assertValidDate`; the leap test only
  # matters in February.
  const DaysInMonth = [31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
  var maxDay = DaysInMonth[m - 1]
  if m == 2 and origYear mod 4 == 0 and
      (origYear mod 100 != 0 or origYear mod 400 == 0):
    maxDay = 29
  doAssert d <= maxDay, "not a valid date"
  var y = origYear
  if m <= 2:
    dec y
  let era = (if y >= 0: y else: y - 399) div 400
  let yoe = y - era * 400 # 0 ..< 400, so the small divisions become shifts
  # (153 * (m + (if m > 2: -3 else: 9)) + 2) div 5, for months 1..12
  const MonthDaysBeforeMar = [306, 337, 0, 31, 61, 92, 122, 153, 184, 214,
    245, 275]
  let doy = MonthDaysBeforeMar[m - 1] + d - 1
  let doe = yoe * 365 + (yoe shr 2) - ((yoe * 41) shr 12) + doy
  let epochDay = int64(era) * 146097 + int64(doe) - 719468
  let seconds = epochDay * 86_400 + int64(p[].hour) * 3600 +
    int64(p[].minute) * 60 + int64(p[].second) + int64(p[].utcOffset)
  duckdb_timestamp(
    micros: seconds * 1_000_000 + int64(p[].nanosecond) div 1_000)

# ---------------------------------------------------------------------------
# DateTime / Date ↔ duckdb_date
# ---------------------------------------------------------------------------

proc toDatetime*(val: DateTime): duckdb_date {.inline.} =
  ## Encodes a `DateTime` as a DuckDB `duckdb_date` (whole days since epoch).
  ## Raises `ValueError` for an uninitialized `DateTime`.
  requireInitialized(val,
    "cannot convert an uninitialized DateTime/Timestamp value to a date")
  let
    timeInfo = val.inZone(utc())
    days = floorDiv(timeInfo.toTime.toUnix, 86_400)
  duckdb_date(days: days.int32)

proc fromDatetime*(val: int32): DateTime {.inline.} =
  ## Decodes `val` days since the Unix epoch into a `DateTime` at midnight UTC.
  ## On 32-bit targets ±infinity raises `ValueError`: std/times cannot
  ## represent it with a 32-bit `int`.
  utcDateTime(val.int64 * 86_400, 0)

proc fromDatetime*(val: duckdb_date): DateTime {.inline.} =
  ## Decodes a DuckDB `duckdb_date` into a `DateTime` at midnight UTC.
  fromDatetime(val.days)

# ---------------------------------------------------------------------------
# Time ↔ duckdb_time
# ---------------------------------------------------------------------------

proc toTime*(val: Time): duckdb_time {.inline.} =
  ## Encodes a `Time` as DuckDB `duckdb_time` micros since midnight.
  let micros = convert(Seconds, Microseconds, val.toUnix)
  duckdb_time(micros: micros)

proc fromTime*(val: int64): Time {.inline.} =
  ## Decodes `val` microseconds since midnight into a `Time`.
  let seconds = val div 1_000_000
  let micros = val mod 1_000_000
  initTime(seconds, micros.int * 1_000)

proc fromTime*(val: duckdb_time): Time {.inline.} =
  ## Decodes a DuckDB `duckdb_time` into a `Time`.
  fromTime(val.micros)

# ---------------------------------------------------------------------------
# TimeInterval ↔ duckdb_interval
# ---------------------------------------------------------------------------

proc toInterval*(val: TimeInterval): duckdb_interval {.inline.} =
  ## Encodes a `TimeInterval` as DuckDB's `duckdb_interval`
  ## (months/days/micros normalized like DuckDB's `INTERVAL`). Every field
  ## counts: years fold into months, weeks into days, and hours down to
  ## nanoseconds into micros. DuckDB intervals have microsecond resolution,
  ## so nanoseconds are truncated toward zero.
  # TimeInterval fields are `int`, which is 32-bit on 32-bit targets, and
  # convert returns its argument's type: widen to int64 before scaling, or an
  # interval of one hour (3.6e9 µs) already overflows there.
  let micros =
    convert(Hours, Microseconds, val.hours.int64) +
    convert(Minutes, Microseconds, val.minutes.int64) +
    convert(Seconds, Microseconds, val.seconds.int64) +
    convert(Milliseconds, Microseconds, val.milliseconds.int64) +
    val.microseconds.int64 +
    val.nanoseconds.int64 div 1_000
  duckdb_interval(
    months: val.months.int32 + int32(val.years * 12),
    days: val.days.int32 + int32(val.weeks * 7),
    micros: micros,
  )

proc fromInterval*(val: duckdb_interval): TimeInterval {.inline.} =
  ## Decodes a DuckDB `duckdb_interval` into a `TimeInterval`, re-splitting
  ## months into years+months.
  let
    years = val.months div 12
    months = val.months mod 12
    hours = val.micros div 3_600_000_000
    mins = (val.micros mod 3_600_000_000) div 60_000_000
    secs = (val.micros mod 60_000_000) div 1_000_000
    micros = val.micros mod 1_000_000
  # initTimeInterval takes `int`: explicit conversions keep this compiling
  # where `int` is 32-bit (hours raises RangeDefect beyond ~245,000 years).
  initTimeInterval(
    years = years.int,
    months = months.int,
    days = val.days.int,
    hours = hours.int,
    minutes = mins.int,
    seconds = secs.int,
    microseconds = micros.int,
  )

# ---------------------------------------------------------------------------
# DuckType-specific decoders (from exp_result.nim — the correct versions)
# ---------------------------------------------------------------------------

proc fromDuckDate*(days: int32): DateTime {.inline.} =
  ## Decodes a COUNT-based DuckDB `DATE` (days since epoch) into a `DateTime`.
  fromDatetime(days)

proc fromDuckTime*(micros: int64): Time {.inline.} =
  ## Decodes a COUNT-based DuckDB `TIME` (micros since midnight) into a `Time`.
  let seconds = micros div 1_000_000
  initTime(seconds, (micros mod 1_000_000).int * 1_000)

proc fromDuckTimestampS*(raw: int64): DateTime {.inline.} =
  ## Decodes a COUNT-based DuckDB `TIMESTAMP_S` (seconds since epoch).
  ##
  ## DuckDB's negative infinity sentinel (``-high(int64)``) and values within
  ## a day of ``low(int64)`` cannot round-trip through `std/times` without an
  ## overflow in `inZone`; they decode to an uninitialized `DateTime`, which
  ## the formatter renders as ``-infinity``. On 32-bit targets +infinity
  ## raises `ValueError`: std/times cannot represent it with a 32-bit `int`.
  const maxEpochDay = high(int64) div 86_400
  let epochDay = floorDiv(raw, 86_400)
  if epochDay < -maxEpochDay or epochDay > maxEpochDay:
    return default(DateTime)
  utcDateTime(raw, 0)

proc fromDuckTimestampMs*(raw: int64): DateTime {.inline.} =
  ## Decodes a COUNT-based DuckDB `TIMESTAMP_MS` (milliseconds since epoch).
  ## On 32-bit targets ±infinity raises `ValueError`: std/times cannot
  ## represent it with a 32-bit `int`.
  let s = floorDiv(raw, 1_000)
  let ms = floorMod(raw, 1_000)
  utcDateTime(s, NanosecondRange(ms.int * 1_000_000))

proc fromDuckTimestampNs*(raw: int64): DateTime {.inline.} =
  ## Decodes a COUNT-based DuckDB `TIMESTAMP_NS` (nanoseconds since epoch).
  let s = floorDiv(raw, 1_000_000_000)
  let ns = floorMod(raw, 1_000_000_000)
  utcDateTime(s, NanosecondRange(ns))

proc decodeDuckDateInto*(dst: var DateTime, kind: DuckType, data: pointer,
    row: int) {.inline.} =
  ## Decodes a DATE/TIMESTAMP cell directly into `dst`, avoiding the temporary
  ## `DateTime` and `=sink` that a value-returning decode would need. The
  ## caller validated `kind` against the planned column.
  case kind
  of DuckType.Date:
    fillUtcDateTime(dst, cast[ptr UncheckedArray[int32]](data)[row].int64 * 86_400,
      NanosecondRange(0))
  of DuckType.Timestamp:
    let raw = cast[ptr UncheckedArray[int64]](data)[row]
    fillUtcDateTime(dst, floorDiv(raw, 1_000_000),
      NanosecondRange(floorMod(raw, 1_000_000).int * 1_000))
  of DuckType.TimestampS:
    let raw = cast[ptr UncheckedArray[int64]](data)[row]
    const maxEpochDay = high(int64) div 86_400
    let epochDay = floorDiv(raw, 86_400)
    if epochDay < -maxEpochDay or epochDay > maxEpochDay:
      dst = default(DateTime)
    else:
      fillUtcDateTime(dst, raw, NanosecondRange(0))
  of DuckType.TimestampMs:
    let raw = cast[ptr UncheckedArray[int64]](data)[row]
    let s = floorDiv(raw, 1_000)
    let ms = floorMod(raw, 1_000)
    fillUtcDateTime(dst, s, NanosecondRange(ms.int * 1_000_000))
  of DuckType.TimestampNs:
    let raw = cast[ptr UncheckedArray[int64]](data)[row]
    let s = floorDiv(raw, 1_000_000_000)
    let ns = floorMod(raw, 1_000_000_000)
    fillUtcDateTime(dst, s, NanosecondRange(ns))
  else:
    dst = default(DateTime)

proc fromDuckTimeTz*(raw: int64): ZonedTime {.inline.} =
  ## Decodes a DuckDB `TIME WITH TIME ZONE` into a `ZonedTime`, applying the
  ## embedded offset to recover the wall-clock time.
  let tmz = duckdb_from_time_tz(cast[duckdb_time_tz](raw))
  let seconds = tmz.time.hour.int * 3600 + tmz.time.min.int * 60 + tmz.time.sec
  let nanoseconds = tmz.time.micros * 1000
  ZonedTime(time: initTime(seconds, nanoseconds), utcOffset: tmz.offset, isDst: false)

proc fromDuckTimestampTz*(raw: int64): ZonedTime {.inline.} =
  ## Decodes a DuckDB `TIMESTAMP WITH TIME ZONE`: microseconds since epoch in
  ## UTC. The zone offset is not part of the stored value; `utcOffset` is
  ## always 0 on read.
  let s = floorDiv(raw, 1_000_000)
  let us = floorMod(raw, 1_000_000)
  ZonedTime(time: initTime(s, us * 1_000), utcOffset: 0, isDst: false)

proc fromDuckTimestampTzNs*(raw: int64): ZonedTime {.inline.} =
  ## Decodes a DuckDB `TIMESTAMPTZ_NS`: nanoseconds since epoch in UTC.
  ## `utcOffset` is always 0 on read, as for `TIMESTAMPTZ`.
  let s = floorDiv(raw, 1_000_000_000)
  let ns = floorMod(raw, 1_000_000_000)
  ZonedTime(time: initTime(s, ns), utcOffset: 0, isDst: false)

proc fromDuckUuid*(raw: duckdb_hugeint): Uuid {.inline.} =
  ## Decodes a DuckDB `UUID` (stored as a big-endian 128-bit int). DuckDB
  ## flips bit 63 of the upper half so `ORDER BY uuid` matches
  ## `ORDER BY uuid::varchar`; this undoes that flip.
  ##
  ## Builds the 16 bytes in place (big-endian halves) and casts them to
  ## `Uuid` (`bytes: array[16, uint8]`, the only field) instead of calling
  ## `uuid4.initUuid`: that out-of-line call went through a stack copy and
  ## was ~70% of `con.all` decode time for a UUID column.
  static: doAssert sizeof(Uuid) == 16
  let hi = cast[uint64](raw.upper) xor 0x8000_0000_0000_0000'u64
  let lo = raw.lower
  var words: array[2, uint64]
  bigEndian64(addr words[0], unsafeAddr hi)
  bigEndian64(addr words[1], unsafeAddr lo)
  cast[Uuid](words)

proc fromDuckEnum*(data: pointer, i: int, kt: DuckType): uint {.inline.} =
  ## Reads the `i`-th enum value from a raw column buffer `data`; the storage
  ## width follows the backing integer type of `kt`. Raises `ValueError` for
  ## non-enum kinds.
  case kt
  of DuckType.UTinyInt:
    cast[ptr UncheckedArray[uint8]](data)[i].uint
  of DuckType.USmallInt:
    cast[ptr UncheckedArray[uint16]](data)[i].uint
  of DuckType.UInteger:
    cast[ptr UncheckedArray[uint32]](data)[i].uint
  else:
    raise newException(ValueError, "enum kind not supported: " & $kt)

proc appendDuckDecimal*(dest: var string, raw: Int128, scale: int8)
proc formatDuckDecimal*(raw: Int128, scale: int8): string

proc fromDuckDecimal*(scale, width: int8, data: pointer, i: int): DecimalType {.inline.} =
  ## Decodes the `i`-th `DECIMAL(scale, width)` value from a raw column
  ## buffer `data`. The storage width selects the in-buffer integer size:
  ## ≤4 int16, ≤9 int32, ≤18 int64, else a duckdb hugeint.
  if width <= 18:
    let raw =
      if width <= 4: cast[ptr UncheckedArray[int16]](data)[i].int64
      elif width <= 9: cast[ptr UncheckedArray[int32]](data)[i].int64
      else: cast[ptr UncheckedArray[int64]](data)[i]
    newDecimalFromInt(raw, scale)
  else:
    let raw = cast[ptr UncheckedArray[duckdb_hugeint]](data)[i]
    newDecimal(formatDuckDecimal(fromHugeInt(raw), scale))

proc appendDuckDecimal*(dest: var string, raw: Int128, scale: int8) =
  ## Appends an unscaled DuckDB DECIMAL value without constructing DecimalType.
  ## The sign is applied to the complete magnitude, which preserves values
  ## between -1 and 0 that a whole/fraction split can otherwise misrender.
  doAssert scale >= 0, "decimal scale must not be negative"
  var factor = i128(1)
  for _ in 0 ..< scale:
    factor = factor * i128(10)
  let negative = raw < zero(Int128)
  let magnitude = if negative: -raw else: raw
  let whole = magnitude div factor
  let fractional = magnitude mod factor
  if negative:
    dest.add '-'
  dest.add $whole
  if scale > 0:
    dest.add '.'
    var divisor = factor div i128(10)
    var remainder = fractional
    for _ in 0 ..< scale:
      let digit = remainder div divisor
      dest.add char(ord('0') + int(digit.lo))
      remainder = remainder mod divisor
      divisor = divisor div i128(10)

proc formatDuckDecimal*(raw: Int128, scale: int8): string =
  ## Formats an unscaled DuckDB DECIMAL value without constructing DecimalType.
  result = newStringOfCap(32)
  appendDuckDecimal(result, raw, scale)

# ---------------------------------------------------------------------------
# Inverse encoders — write path for Vector[kt][] =
# ---------------------------------------------------------------------------

proc toNanosSinceEpoch(unix: int64, nanosecond: int,
                       what: static string): int64 {.inline.} =
  ## Packs a Unix second count and nanosecond into 64-bit nanoseconds since the
  ## epoch, raising `ValueError` outside the representable years 1677 to 2262.
  const Billion = 1_000_000_000'i64
  var s = unix
  var ns = int64(nanosecond)
  if s < 0: # count from the next second, so the lowest value does not overflow
    inc s
    ns -= Billion
  const (maxS, maxNs) = (high(int64) div Billion, high(int64) mod Billion)
  if s > maxS or s < -maxS or (s == maxS and ns > maxNs) or
      (s == -maxS and ns < -maxNs):
    raise newException(ValueError,
      "time is out of range for " & what & " (years 1677 to 2262)")
  s * Billion + ns

proc toDuckTimestampS*(val: DateTime): int64 {.inline.} =
  ## Encodes `val` as a COUNT-based DuckDB `TIMESTAMP_S` (seconds since epoch).
  ## Raises `ValueError` for an uninitialized `DateTime`.
  requireInitialized(val,
    "cannot encode an uninitialized DateTime/Timestamp value as TIMESTAMP_S")
  let t = val.inZone(utc()).toTime
  t.toUnix

proc toDuckTimestampMs*(val: DateTime): int64 {.inline.} =
  ## Encodes `val` as a COUNT-based DuckDB `TIMESTAMP_MS` (milliseconds since epoch).
  ## Raises `ValueError` for an uninitialized `DateTime`.
  requireInitialized(val,
    "cannot encode an uninitialized DateTime/Timestamp value as TIMESTAMP_MS")
  let t = val.inZone(utc()).toTime
  t.toUnix * 1000 + (t.nanosecond div 1_000_000)

proc toDuckTimestampNs*(val: DateTime): int64 {.inline.} =
  ## Encodes `val` as a COUNT-based DuckDB `TIMESTAMP_NS` (nanoseconds since epoch).
  ## Raises `ValueError` for an uninitialized `DateTime` or a time outside the
  ## years 1677 to 2262 that 64-bit nanoseconds can hold.
  requireInitialized(val,
    "cannot encode an uninitialized DateTime/Timestamp value as TIMESTAMP_NS")
  let t = val.inZone(utc()).toTime
  toNanosSinceEpoch(t.toUnix, t.nanosecond, "TIMESTAMP_NS")

proc toDuckTimeTz*(val: ZonedTime): int64 {.inline.} =
  ## Encodes a `ZonedTime` as a DuckDB `TIME WITH TIME ZONE`, packing the
  ## micros and offset into DuckDB's bit layout.
  let micros = val.time.toUnix * 1_000_000 + (val.time.nanosecond div 1_000)
  let packed = duckdb_create_time_tz(cast[int64](micros), int32(val.utcOffset))
  cast[int64](packed.bits)

proc toDuckTimestampTz*(val: ZonedTime): int64 {.inline.} =
  ## Encodes `val` as a COUNT-based DuckDB `TIMESTAMP WITH TIME ZONE`: the
  ## instant `val.time` as UTC microseconds since epoch. `utcOffset` is
  ## display metadata and is not applied; convert a wall-clock time to an
  ## instant first if needed.
  val.time.toUnix * 1_000_000 + (val.time.nanosecond div 1_000)

proc toDuckTimestampTzNs*(val: ZonedTime): int64 {.inline.} =
  ## Encodes the instant `val.time` as a DuckDB `TIMESTAMPTZ_NS`. `utcOffset`
  ## is not applied, as for `TIMESTAMPTZ`. Raises `ValueError` outside the
  ## years 1677 to 2262, which is all that 64-bit nanoseconds can hold.
  toNanosSinceEpoch(val.time.toUnix, val.time.nanosecond, "TIMESTAMPTZ_NS")

proc toDuckUuid*(val: Uuid): duckdb_hugeint {.inline.} =
  ## Encodes a `Uuid` as the DuckDB `UUID` int (big-endian with bit 63 of the
  ## upper half flipped so DuckDB's order matches `uuid::varchar`).
  var hi: uint64 = 0
  var lo: uint64 = 0
  for b in 0 .. 7:
    hi = hi or (uint64(val.bytes[b]) shl ((7 - b) * 8))
    lo = lo or (uint64(val.bytes[8 + b]) shl ((7 - b) * 8))
  duckdb_hugeint(
    upper: cast[int64](hi xor 0x8000_0000_0000_0000'u64),
    lower: lo,
  )

const
  DecimalWordBase = block:
    ## `10^MPD_RDIGITS`: the radix of one mpdecimal coefficient word
    ## (10^19 on 64-bit targets, 10^9 on 32-bit).
    var b = 1'u64
    for _ in 0 ..< MPD_RDIGITS:
      b *= 10'u64
    b
  Pow10u = [1'u64, 10'u64, 100'u64, 1_000'u64, 10_000'u64, 100_000'u64,
    1_000_000'u64, 10_000_000'u64, 100_000_000'u64, 1_000_000_000'u64,
    10_000_000_000'u64, 100_000_000_000'u64, 1_000_000_000_000'u64,
    10_000_000_000_000'u64, 100_000_000_000_000'u64, 1_000_000_000_000_000'u64,
    10_000_000_000_000_000'u64, 100_000_000_000_000_000'u64,
    1_000_000_000_000_000_000'u64, 10_000_000_000_000_000_000'u64]
  MaxWordForShift = block:
    ## Largest `uint64` coefficient that `* 10^shift` does not overflow.
    var a: array[20, uint64]
    for i in 0 .. 19:
      a[i] = high(uint64) div Pow10u[i]
    a

template decInt128(magnitude: uint64, negative: bool): Int128 =
  ## Builds the signed 128-bit value directly (two's complement).
  if negative:
    if magnitude == 0: Int128(hi: 0'i64, lo: 0'u64)
    else: Int128(hi: -1'i64, lo: 0'u64 - magnitude)
  else:
    Int128(hi: 0'i64, lo: magnitude)

{.push checks: off.} # all indices/overflows below are bounded by construction
proc toDuckDecimal*(val: DecimalType, width: int8, scale: int8): Int128 {.inline.} =
  ## Encodes a `DecimalType` as the unscaled `Int128` DuckDB stores for a
  ## `DECIMAL(width, scale)`. Non-finite values (`NaN`, `Inf`) encode as 0.
  ##
  ## Reads mpdecimal's coefficient words directly (`mpd_t`: little-endian base
  ## `10^MPD_RDIGITS` words at `data[0 ..< len]`, value `coeff * 10^exp`,
  ## `flags` bit `MPD_NEG`/`MPD_SPECIAL`) instead of formatting to a decimal
  ## string and parsing it back. Rounds to `scale` digits half-up on the
  ## magnitude (first dropped digit >= 5), like the string path did.
  if val.x.isNil:
    return zero(Int128)
  let x = val.x
  if (x.flags and MPD_SPECIAL) != 0:
    return zero(Int128)
  let n = int(x.len)
  if n <= 0:
    return zero(Int128)
  let words = cast[ptr UncheckedArray[mpd_uint_t]](x.data)
  let shift = int64(x.exp) + int64(scale)
  let negative = (x.flags and MPD_NEG) != 0
  # Fast path: a single coefficient word fits in uint64; keep the arithmetic
  # 64-bit and build the Int128 once.
  if n == 1:
    let w0 = uint64(words[0])
    if shift == 0:
      return decInt128(w0, negative)
    if shift > 0:
      if shift <= 19 and w0 <= MaxWordForShift[shift]:
        return decInt128(w0 * Pow10u[shift], negative)
    else:
      let k = -shift
      if k <= 19:
        var q = 0'u64
        var dropped = 0'u64
        if k == 19:
          dropped = (w0 div 1_000_000_000_000_000_000'u64) mod 10
        else:
          q = w0 div Pow10u[k]
          dropped = (w0 div Pow10u[k - 1]) mod 10
        if dropped >= 5:
          inc q
        return decInt128(q, negative)
  var mag = zero(Int128)
  if shift >= 0:
    mag = i128(uint64(words[n - 1]))
    for i in countdown(n - 2, 0):
      mag = mag * i128(DecimalWordBase) + i128(uint64(words[i]))
    for _ in 0'u64 ..< uint64(shift):
      mag = mag * i128(10)
  else:
    let k = uint64(-shift)
    let w = int(k div uint64(MPD_RDIGITS))
    let r = int(k mod uint64(MPD_RDIGITS))
    if w < n:
      var hi = zero(Int128)
      if w + 1 < n:
        hi = i128(uint64(words[n - 1]))
        for i in countdown(n - 2, w + 1):
          hi = hi * i128(DecimalWordBase) + i128(uint64(words[i]))
      if r == 0:
        mag = hi * i128(DecimalWordBase) + i128(uint64(words[w]))
      else:
        let p = Pow10u[r]
        mag = hi * i128(DecimalWordBase div p) +
          i128(uint64(words[w]) div p)
    # The most significant dropped digit decides rounding.
    var dropped = 0'u64
    if r > 0:
      if w < n:
        dropped = (uint64(words[w]) div Pow10u[r - 1]) mod 10
    elif w >= 1 and w - 1 < n:
      dropped = (uint64(words[w - 1]) div Pow10u[MPD_RDIGITS - 1]) mod 10
    if dropped >= 5:
      mag = mag + one(Int128)
  if negative:
    mag = -mag
  result = mag
{.pop.}
