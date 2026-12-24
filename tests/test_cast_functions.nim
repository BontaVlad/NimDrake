import std/strutils
import unittest2
import ../src/nimdrake

var castCalls = 0

proc parseOrderId(s: string): int64 =
  inc castCalls
  if s.len == 0:
    raise newException(ValueError, "empty order id")
  for c in s:
    if c notin {'0'..'9'}:
      raise newException(ValueError, "bad order id: " & s)
  parseBiggestInt(s)

type
  Mood = enum
    happy, sad, curious

test "VARCHAR -> alias BIGINT with CAST and NULL":
  let con = newDatabase().connect()
  let orderId = con.createAliasType("order_id", "BIGINT", orReplace = true)
  castCalls = 0
  con.registerCast(newLogicalType(DuckType.Varchar), orderId, f = parseOrderId)
  for chunk in con.execute("SELECT CAST('42' AS order_id)"):
    let v = chunk.bindAs(0, DuckType.BigInt)
    check v.valid(0)
    check v[0] == 42
  check castCalls == 1
  let before = castCalls
  for chunk in con.execute(
      "SELECT CAST(NULL::VARCHAR AS order_id), CAST('7' AS order_id)"):
    let nullV = chunk.bindAs(0, DuckType.BigInt)
    let okV = chunk.bindAs(1, DuckType.BigInt)
    check not nullV.valid(0)
    check okV.valid(0)
    check okV[0] == 7
  check castCalls == before + 1

test "VARCHAR -> ENUM uses labels":
  let con = newDatabase().connect()
  let moodType = con.createType(Mood, "mood", orReplace = true)
  con.registerCast(newLogicalType(DuckType.Varchar), moodType,
    f = proc(s: string): string =
      if s == "HAPPY": "happy" else: s)
  for chunk in con.execute(
      "SELECT CAST('HAPPY' AS mood)::VARCHAR, CAST('sad' AS mood)::VARCHAR"):
    let a = chunk.bindAs(0, DuckType.Varchar)
    let b = chunk.bindAs(1, DuckType.Varchar)
    check a[0] == "happy"
    check b[0] == "sad"

test "CAST failure carries the Nim exception message":
  let con = newDatabase().connect()
  let orderId = con.createAliasType("order_id", "BIGINT", orReplace = true)
  con.registerCast(newLogicalType(DuckType.Varchar), orderId, f = parseOrderId)
  var msg = ""
  try:
    discard con.execute("SELECT CAST('oops' AS order_id)")
  except OperationError as e:
    msg = e.msg
  check "bad order id: oops" in msg

test "ENUM -> alias BIGINT uses the label":
  let con = newDatabase().connect()
  let moodType = con.createType(Mood, "mood", orReplace = true)
  let orderId = con.createAliasType("order_id", "BIGINT", orReplace = true)
  con.registerCast(moodType, orderId, f = proc(label: string): int64 =
    if label == "sad": 999 else: 0)
  for chunk in con.execute(
      "SELECT CAST(CAST('sad' AS mood) AS order_id), " &
      "CAST(CAST('happy' AS mood) AS order_id)"):
    let bad = chunk.bindAs(0, DuckType.BigInt)
    let happy = chunk.bindAs(1, DuckType.BigInt)
    check bad[0] == 999
    check happy[0] == 0

test "TRY_CAST NULLs only bad rows over 5000 rows":
  let con = newDatabase().connect()
  let orderId = con.createAliasType("order_id", "BIGINT", orReplace = true)
  castCalls = 0
  con.registerCast(newLogicalType(DuckType.Varchar), orderId, f = parseOrderId)
  var wrong = false
  var nullCount = 0
  var validCount = 0
  for chunk in con.execute("""
    SELECT i, TRY_CAST(
      CASE WHEN i % 3 = 0 THEN 'bad'
           WHEN i % 5 = 0 THEN NULL
           ELSE (i + 1)::VARCHAR END AS order_id) AS v
    FROM range(6000) t(i)
  """):
    let idxs = chunk.bindAs(0, DuckType.BigInt)
    let vals = chunk.bindAs(1, DuckType.BigInt)
    for r in 0 ..< chunk.len:
      let i = idxs[r]
      if i mod 3 == 0 or i mod 5 == 0:
        if vals.valid(r):
          wrong = true
        inc nullCount
      else:
        if not vals.valid(r) or vals[r] != i + 1:
          wrong = true
        inc validCount
  check not wrong
  check nullCount == 2800
  check validCount == 3200
  check castCalls == 5200

test "implicit cast is used by INSERT":
  let con = newDatabase().connect()
  let orderId = con.createAliasType("order_id", "BIGINT", orReplace = true)
  castCalls = 0
  con.registerCast(newLogicalType(DuckType.Varchar), orderId, implicitCost = 1,
    f = parseOrderId)
  con.execute("CREATE TABLE orders (id order_id)")
  con.execute("INSERT INTO orders VALUES ('10'), ('20')")
  check castCalls == 2
  var got: seq[int64]
  for chunk in con.execute("SELECT id FROM orders ORDER BY id"):
    let v = chunk.bindAs(0, DuckType.BigInt)
    for i in 0 ..< v.len:
      got.add v[i]
  check got == @[10'i64, 20'i64]

test "dropping the connection frees the cast closure":
  block:
    let db = newDatabase()
    let con = db.connect()
    let orderId = con.createAliasType("order_id", "BIGINT", orReplace = true)
    let marker = "marker"
    con.registerCast(newLogicalType(DuckType.Varchar), orderId, f = proc(s: string): int64 =
      if marker.len == 0:
        raise newException(ValueError, "unreachable")
      parseOrderId(s))
    for chunk in con.execute("SELECT CAST('5' AS order_id)"):
      let v = chunk.bindAs(0, DuckType.BigInt)
      check v[0] == 5
  GC_fullCollect()

test "enum types read back from a result, and out-of-range enum indexes":
  let con = newDatabase().connect()
  con.execute("CREATE TYPE size AS ENUM ('small', 'large')")
  let sizeType = con.execute("SELECT 'small'::size AS s").columns[0].ltype
  con.registerCast(newLogicalType(DuckType.BigInt), sizeType,
    proc(x: int64): uint = uint(x))
  check con.value(string, "SELECT (1::BIGINT::size)::VARCHAR") == "large"
  var msg = ""
  try:
    discard con.execute("SELECT 7::BIGINT::size")
  except OperationError as e:
    msg = e.msg
  check "enum index out of range: 7" in msg
