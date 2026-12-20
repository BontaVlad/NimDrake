import std/options
import unittest2
import ../src/[database, query, scalar_functions, types, qresult, complex, exceptions]

proc namedDouble(x: int64): int64 = x * 2

test "registerScalar(name, proc) registers the proc under the SQL name":
  let con = newDatabase().connect()
  con.registerScalar("doubled", namedDouble)
  check con.execute(
    "SELECT doubled(21::BIGINT)").scalar(DuckType.BigInt) == 42
  expect(OperationError):
    discard con.execute("SELECT namedDouble(21::BIGINT)")

test "registerScalar(name, lambda) for a float lambda":
  let con = newDatabase().connect()
  con.registerScalar("tax", proc(x: float64): float64 = x * 1.2)
  check con.execute("SELECT tax(10.0)").scalar(DuckType.Double) == 12.0
  check con.execute("SELECT tax(5.0)").scalar(DuckType.Double) == 6.0

test "registerScalar(name, lambda) with several parameters":
  let con = newDatabase().connect()
  con.registerScalar("minus", proc(a, b: int64): int64 = a - b)
  check con.execute(
    "SELECT minus(10::BIGINT, 4::BIGINT)").scalar(DuckType.BigInt) == 6

test "registerScalar(name, lambda) with Option params and return":
  let con = newDatabase().connect()
  con.registerScalar("orZero", proc(x: Option[int64]): int64 =
    if x.isSome: x.get else: 0'i64)
  con.registerScalar("safeHalf", proc(x: Option[int64]): Option[float64] =
    if x.isSome: some(x.get.float64 / 2.0) else: none(float64))

  check con.execute(
    "SELECT orZero(NULL::BIGINT)").scalar(DuckType.BigInt) == 0
  check con.execute(
    "SELECT orZero(7::BIGINT)").scalar(DuckType.BigInt) == 7
  check con.execute(
    "SELECT safeHalf(9::BIGINT)").scalar(DuckType.Double) == 4.5
  check con.execute(
    "SELECT safeHalf(NULL::BIGINT) IS NULL").scalar(DuckType.Boolean) == true

test "registerScalar(name, proc) keeps Option handling from the proc":
  proc label(s: Option[string]): string =
    if s.isSome: s.get else: "missing"
  let con = newDatabase().connect()
  con.registerScalar("nilLabel", label)
  check con.execute(
    "SELECT nilLabel(NULL::VARCHAR)").scalar(DuckType.Varchar) == "missing"
  check con.execute(
    "SELECT nilLabel('ok'::VARCHAR)").scalar(DuckType.Varchar) == "ok"

test "registerScalar(name, lambda) zero-parameter lambda":
  let con = newDatabase().connect()
  con.registerScalar("answer", proc(): int64 = 42'i64)
  check con.execute("SELECT answer()").scalar(DuckType.BigInt) == 42

test "registerScalar(con, procSym) existing form is unchanged":
  let con = newDatabase().connect()
  con.registerScalar(namedDouble)
  check con.execute(
    "SELECT namedDouble(21::BIGINT)").scalar(DuckType.BigInt) == 42
