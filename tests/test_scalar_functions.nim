import std/options
import unittest2
import ../src/[database, query, scalar_functions, types, qresult, exceptions]

# ── T1 ──────────────────────────────────────────────────────────────────────
proc intAdd(a, b: int64): int64 = a + b

test "T1: int64 add via UDF":
  let duck = newDatabase().connect()
  duck.registerScalar(intAdd)
  let r = duck.execute("SELECT intAdd(3::BIGINT, 4::BIGINT)")
  for chunk in r:
    let v = chunk.vector(0).bindAs DuckType.BigInt
    check v[0] == 7'i64

# ── T2: supported types ─────────────────────────────────────────────────────
proc boolFromInt(x: int32): bool = x != 0
proc tinyRoundtrip(x: int8): int8 = x
proc smallRoundtrip(x: int16): int16 = x
proc intRoundtrip(x: int32): int32 = x
proc bigRoundtrip(x: int64): int64 = x
proc doubleRoundtrip(x: float64): float64 = x
proc upperGreeting(s: string): string = "HELLO, " & s & "!"

test "T2a: bool return (from int32 input)":
  let duck = newDatabase().connect()
  duck.registerScalar(boolFromInt)
  let r = duck.execute("SELECT boolFromInt(1::INTEGER), boolFromInt(0::INTEGER)")
  for chunk in r:
    let v0 = chunk.vector(0).bindAs DuckType.Boolean
    let v1 = chunk.vector(1).bindAs DuckType.Boolean
    check v0[0] == true
    check v1[0] == false

test "T2b: int8 (TINYINT) round-trip":
  let duck = newDatabase().connect()
  duck.registerScalar(tinyRoundtrip)
  let r = duck.execute("SELECT tinyRoundtrip(42::TINYINT)")
  for chunk in r:
    let v = chunk.vector(0).bindAs DuckType.TinyInt
    check v[0] == 42'i8

test "T2c: int16 (SMALLINT) round-trip":
  let duck = newDatabase().connect()
  duck.registerScalar(smallRoundtrip)
  let r = duck.execute("SELECT smallRoundtrip(1000::SMALLINT)")
  for chunk in r:
    let v = chunk.vector(0).bindAs DuckType.SmallInt
    check v[0] == 1000'i16

test "T2d: int32 (INTEGER) round-trip":
  let duck = newDatabase().connect()
  duck.registerScalar(intRoundtrip)
  let r = duck.execute("SELECT intRoundtrip(99999::INTEGER)")
  for chunk in r:
    let v = chunk.vector(0).bindAs DuckType.Integer
    check v[0] == 99999'i32

test "T2e: int64 (BIGINT) round-trip":
  let duck = newDatabase().connect()
  duck.registerScalar(bigRoundtrip)
  let r = duck.execute("SELECT bigRoundtrip(9999999999::BIGINT)")
  for chunk in r:
    let v = chunk.vector(0).bindAs DuckType.BigInt
    check v[0] == 9999999999'i64

test "T2f: float64 (DOUBLE) round-trip":
  let duck = newDatabase().connect()
  duck.registerScalar(doubleRoundtrip)
  let r = duck.execute("SELECT doubleRoundtrip(3.14159::DOUBLE)")
  for chunk in r:
    let v = chunk.vector(0).bindAs DuckType.Double
    check v[0] == 3.14159

test "T2g: varchar (string) passthrough":
  let duck = newDatabase().connect()
  duck.registerScalar(upperGreeting)
  let r = duck.execute("SELECT upperGreeting('world'::VARCHAR)")
  for chunk in r:
    let v = chunk.vector(0).bindAs DuckType.Varchar
    check v[0] == "HELLO, world!"

# ── T3: NULL propagation ────────────────────────────────────────────────────
proc identityBig(x: int64): int64 = x

test "T3: NULL input → NULL output":
  let duck = newDatabase().connect()
  duck.registerScalar(identityBig)
  let r = duck.execute("SELECT identityBig(NULL::BIGINT)")
  for chunk in r:
    let v = chunk.vector(0).bindAs DuckType.BigInt
    check not v.valid(0)

# ── T4: exception handling ──────────────────────────────────────────────────
proc alwaysCrash(x: int32): int32 =
  raise newException(ValueError, "boom!")

test "T4: exception in UDF body produces error result":
  let duck = newDatabase().connect()
  duck.registerScalar(alwaysCrash)
  expect(OperationError):
    discard duck.execute("SELECT alwaysCrash(1)")

# ── T10: zero-param scalar ──────────────────────────────────────────────────
proc theAnswer(): int64 = 42

test "T10: zero-param constant function":
  let duck = newDatabase().connect()
  duck.registerScalar(theAnswer)
  let r = duck.execute("SELECT theAnswer()")
  for chunk in r:
    let v = chunk.vector(0).bindAs DuckType.BigInt
    check v[0] == 42'i64

# ── T11: three params ───────────────────────────────────────────────────────
proc sumThree(a, b, c: int64): int64 = a + b + c

test "T11: three-param scalar":
  let duck = newDatabase().connect()
  duck.registerScalar(sumThree)
  let r = duck.execute("SELECT sumThree(1::BIGINT, 2::BIGINT, 3::BIGINT)")
  for chunk in r:
    let v = chunk.vector(0).bindAs DuckType.BigInt
    check v[0] == 6'i64

# ── T12: UDF in WHERE clause ────────────────────────────────────────────────
proc isPositive(x: int64): bool = x > 0

test "T12: UDF in WHERE clause":
  let duck = newDatabase().connect()
  duck.registerScalar(isPositive)
  let r = duck.execute(
    "SELECT i FROM (VALUES (-1), (0), (1), (2)) AS t(i) WHERE isPositive(i)")
  var collected: seq[int32]
  for chunk in r:
    let v = chunk.vector(0).bindAs DuckType.Integer
    for i in 0 ..< v.len:
      collected.add v[i]
  check collected == @[1'i32, 2]

# ── Compile-time rejection tests ────────────────────────────────────────────

proc voidRet(): void = discard

test "T5: void return rejected":
  let duck = newDatabase().connect()
  check not compiles(duck.registerScalar(voidRet))

proc genericDummy[T](x: T): int64 = 0

test "T6: generic proc rejected":
  let duck = newDatabase().connect()
  check not compiles(duck.registerScalar(genericDummy))

proc defaultParam(x: int64 = 0): int64 = x

test "T7: default param value rejected":
  let duck = newDatabase().connect()
  check not compiles(duck.registerScalar(defaultParam))

test "T8: non-proc symbol rejected":
  let duck = newDatabase().connect()
  # use a type as the second argument instead of a proc
  check not compiles(duck.registerScalar(int64))

# ── Additional UDF macro coverage ─────────────────────────────────────────────

test "T13: NULL in middle of input row propagates to output":
  proc threeParams(a, b, c: int64): int64 = a + b + c
  let duck = newDatabase().connect()
  duck.registerScalar(threeParams)
  let r = duck.execute(
    "SELECT threeParams(1::BIGINT, NULL::BIGINT, 3::BIGINT)")
  for chunk in r:
    let v = chunk.vector(0).bindAs DuckType.BigInt
    check not v.valid(0)

test "T14: UDF called twice on same connection":
  proc doubler(x: int64): int64 = x * 2
  let conn = newDatabase().connect()
  conn.registerScalar(doubler)
  for chunk in conn.execute("SELECT doubler(5::BIGINT)"):
    check chunk.bindAs(0, DuckType.BigInt)[0] == 10'i64
  for chunk in conn.execute("SELECT doubler(7::BIGINT)"):
    check chunk.bindAs(0, DuckType.BigInt)[0] == 14'i64

# ── Option params / returns ──────────────────────────────────────────────────
proc coalesceLabel(s: Option[string]): string =
  if s.isSome: s.get else: "missing"

test "T15: Option param receives NULL and non-NULL (literal constants)":
  let duck = newDatabase().connect()
  duck.registerScalar(coalesceLabel)
  let r = duck.execute(
    "SELECT coalesceLabel(NULL::VARCHAR), coalesceLabel('hello'::VARCHAR)")
  for chunk in r:
    let nullArg = chunk.vector(0).bindAs DuckType.Varchar
    let someArg = chunk.vector(1).bindAs DuckType.Varchar
    check nullArg.valid(0)
    check nullArg[0] == "missing"
    check someArg[0] == "hello"

test "T15b: Option param over a column with NULL rows":
  let duck = newDatabase().connect()
  duck.registerScalar(coalesceLabel)
  var got: seq[string]
  for chunk in duck.execute("""
      SELECT coalesceLabel(v)
      FROM (VALUES (1, 'a'), (2, NULL::VARCHAR), (3, 'b')) t(id, v)
      ORDER BY id
  """):
    let v = chunk.vector(0).bindAs DuckType.Varchar
    for i in 0 ..< v.len:
      got.add v[i]
  check got == @["a", "missing", "b"]

proc safeDiv(a, b: int64): Option[float64] =
  if b == 0: none(float64) else: some(a.float64 / b.float64)

test "T16: Option return produces NULL on none; plain NULL propagates":
  let duck = newDatabase().connect()
  duck.registerScalar(safeDiv)
  let r = duck.execute("""
    SELECT
      safeDiv(10::BIGINT, 2::BIGINT),
      safeDiv(10::BIGINT, 0::BIGINT),
      safeDiv(NULL::BIGINT, 2::BIGINT)
  """)
  for chunk in r:
    let ok = chunk.vector(0).bindAs DuckType.Double
    let divZero = chunk.vector(1).bindAs DuckType.Double
    let nullInput = chunk.vector(2).bindAs DuckType.Double
    check ok.valid(0)
    check ok[0] == 5.0
    check not divZero.valid(0)
    check not nullInput.valid(0)

var mixedCalls = 0

proc mixedAdd(opt: Option[int64], plain: int64): int64 =
  inc mixedCalls
  let base = if opt.isSome: opt.get else: 10'i64
  base + plain

test "T17: mixed Option + plain param; NULL plain skips body":
  let duck = newDatabase().connect()
  duck.registerScalar(mixedAdd)
  mixedCalls = 0
  for chunk in duck.execute("SELECT mixedAdd(1::BIGINT, NULL::BIGINT)"):
    let v = chunk.vector(0).bindAs DuckType.BigInt
    check not v.valid(0)
  check mixedCalls == 0

  for chunk in duck.execute(
      "SELECT mixedAdd(NULL::BIGINT, 5::BIGINT), " &
      "mixedAdd(2::BIGINT, 5::BIGINT)"):
    let noneOpt = chunk.vector(0).bindAs DuckType.BigInt
    let someOpt = chunk.vector(1).bindAs DuckType.BigInt
    check noneOpt.valid(0)
    check noneOpt[0] == 15'i64
    check someOpt[0] == 7'i64
  check mixedCalls == 2

test "T18: Option param over multi-chunk column input":
  let duck = newDatabase().connect()
  duck.registerScalar(coalesceLabel)
  duck.execute("""
    CREATE TABLE labels AS
    SELECT CASE WHEN i % 2 = 0 THEN NULL ELSE 'v' END AS v
    FROM range(5000) t(i)
  """)
  var missing = 0
  var present = 0
  for chunk in duck.execute("SELECT coalesceLabel(v) FROM labels"):
    let v = chunk.vector(0).bindAs DuckType.Varchar
    for i in 0 ..< v.len:
      if v[i] == "missing": inc missing else: inc present
  check missing == 2500
  check present == 2500

test "T19: Option param with constant literal over multi-row input":
  let duck = newDatabase().connect()
  duck.registerScalar(coalesceLabel)
  var gotNulls = 0
  var gotVals = 0
  for chunk in duck.execute(
      "SELECT coalesceLabel(NULL::VARCHAR), coalesceLabel('const'::VARCHAR) " &
      "FROM range(100) t(i)"):
    let a = chunk.vector(0).bindAs DuckType.Varchar
    let b = chunk.vector(1).bindAs DuckType.Varchar
    for i in 0 ..< a.len:
      if a[i] == "missing": inc gotNulls
      if b[i] == "const": inc gotVals
  check gotNulls == 100
  check gotVals == 100

var plainCalls = 0

proc plainAdd(a, b: int64): int64 =
  inc plainCalls
  a + b

test "T20: plain no-Option UDF still propagates NULL without calling body":
  let duck = newDatabase().connect()
  duck.registerScalar(plainAdd)
  plainCalls = 0
  for chunk in duck.execute(
      "SELECT plainAdd(NULL::BIGINT, 2::BIGINT), " &
      "plainAdd(3::BIGINT, 4::BIGINT)"):
    let withNull = chunk.vector(0).bindAs DuckType.BigInt
    let ok = chunk.vector(1).bindAs DuckType.BigInt
    check not withNull.valid(0)
    check ok[0] == 7'i64
  check plainCalls == 1

type NotADuck = object

proc nestedOptionParam(x: Option[Option[int64]]): int64 = 0
proc badOptionParam(x: Option[NotADuck]): int64 = 0
proc nestedOptionRet(x: int64): Option[Option[int64]] =
  none(Option[int64])
proc badOptionRet(x: int64): Option[NotADuck] =
  none(NotADuck)

test "T21: unsupported Option signatures rejected":
  let duck = newDatabase().connect()
  check not compiles(duck.registerScalar(nestedOptionParam))
  check not compiles(duck.registerScalar(badOptionParam))
  check not compiles(duck.registerScalar(nestedOptionRet))
  check not compiles(duck.registerScalar(badOptionRet))

# Nim `int`/`uint` parameters map to BIGINT/UBIGINT. On 32-bit targets `int`
# is narrower than the vector's int64, so the generated call converts.
proc nativeIntAdd(a: int, b: uint): int = a + int(b)
proc nativeOptInt(x: Option[int]): int = (if x.isSome: x.get else: -1)

test "T22: native int / uint / Option[int] params":
  let duck = newDatabase().connect()
  duck.registerScalar(nativeIntAdd)
  duck.registerScalar(nativeOptInt)
  for chunk in duck.execute(
      "SELECT nativeIntAdd(40::BIGINT, 2::UBIGINT), " &
      "nativeOptInt(7::BIGINT), nativeOptInt(NULL::BIGINT)"):
    check chunk.vector(0).bindAs(DuckType.BigInt)[0] == 42
    check chunk.vector(1).bindAs(DuckType.BigInt)[0] == 7
    check chunk.vector(2).bindAs(DuckType.BigInt)[0] == -1
