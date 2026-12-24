## Extended scalar UDF tests: varargs, overload sets, enum/decimal/list/STRUCT
## parameters and results, NULL handling and larger row counts.
import std/[options, strutils]
import unittest2
import ../src/nimdrake

type
  Color = enum
    red, green, blue

  Point = object
    x: int64
    label: string

  Tagged = object
    id: int64
    note: Option[string]

proc sumVar(xs: openArray[int64]): int64 =
  for x in xs: result += x

proc badVarargs(xs: openArray[Option[int64]]): int64 = 0

proc weightedVar(base: int64; xs: openArray[int64]): int64 =
  result = base
  for x in xs: result += x

proc revSeq(xs: seq[int64]): seq[int64] =
  for i in countdown(xs.high, 0): result.add(xs[i])

proc maybeRev(xs: seq[int64]): Option[seq[int64]] =
  if xs.len == 0: none(seq[int64])
  else: some(revSeq(xs))

proc seqLenOpt(xs: Option[seq[int64]]): Option[int64] =
  if xs.isSome: some(xs.get.len.int64) else: none(int64)

proc tally(xs: seq[int64]): int64 =
  for x in xs: result += x

proc echoDecimal(p: DecimalType): DecimalType = p

proc describeDecimal(p: DecimalType): string = $p

proc movePoint(p: Point): Point =
  Point(x: p.x + 1, label: p.label & "!")

proc retag(t: Tagged): Tagged =
  Tagged(
    id: t.id + 1,
    note: if t.note.isSome: some("[" & t.note.get & "]") else: none(string),
  )

proc nextColor(c: Color): Color =
  case c
  of red: green
  of green: blue
  of blue: red

proc colorName(): Color = green

proc nullPlain(x: int64): int64 = x + 1
proc nullOption(x: Option[int64]): int64 =
  if x.isSome: x.get + 1 else: -1
proc maybeNull(x: int64): Option[int64] =
  if x < 0: none(int64) else: some(x * 2)

proc descInt(x: int64): string = "int:" & $x
proc descText(s: string): string = "text:" & s
proc descPair(x, y: int64): string = "pair:" & $x & "," & $y

proc addOne(x: int64): int64 = x + 1

proc scalarString(con: Connection, sql: string): string =
  con.execute(sql).scalar(DuckType.Varchar)

proc scalarBig(con: Connection, sql: string): int64 =
  con.execute(sql).scalar(DuckType.BigInt)

test "varargs: zero, one and many arguments":
  let con = newDatabase().connect()
  con.registerScalar(sumVar)
  check scalarBig(con, "SELECT sumVar()") == 0
  check scalarBig(con, "SELECT sumVar(7::BIGINT)") == 7
  check scalarBig(con, "SELECT sumVar(1::BIGINT, 2, 3, 4)") == 10
  check scalarBig(con,
    "SELECT sum(sumVar(i::BIGINT, i + 1, i + 2))::BIGINT FROM range(5) t(i)") == 45

test "varargs: fixed parameters before the varargs list":
  let con = newDatabase().connect()
  con.registerScalar(weightedVar)
  check scalarBig(con, "SELECT weightedVar(10::BIGINT)") == 10
  check scalarBig(con, "SELECT weightedVar(10::BIGINT, 1, 2, 3)") == 16

test "varargs: Option elements rejected at compile time":
  let con = newDatabase().connect()
  check not compiles(con.registerScalar(badVarargs))

test "varargs: NULL in any argument gives NULL":
  let con = newDatabase().connect()
  con.registerScalar(sumVar)
  con.registerScalar(weightedVar)
  check con.execute(
    "SELECT sumVar(1::BIGINT, NULL::BIGINT, 3) IS NULL"
  ).scalar(DuckType.Boolean)
  check con.execute(
    "SELECT weightedVar(NULL::BIGINT, 1, 2) IS NULL"
  ).scalar(DuckType.Boolean)

test "overloads: chosen by type and by argument count":
  let con = newDatabase().connect()
  con.registerScalarOverloads("describe_value", descInt, descText, descPair)
  check scalarString(con, "SELECT describe_value(7::BIGINT)") == "int:7"
  check scalarString(con, "SELECT describe_value('hi'::VARCHAR)") == "text:hi"
  check scalarString(
    con, "SELECT describe_value(2::BIGINT, 3::BIGINT)") == "pair:2,3"

test "overloads: lambdas with different parameter types":
  let con = newDatabase().connect()
  con.registerScalarOverloads("kind",
    proc(x: int64): string = "integer",
    proc(x: float64): string = "double")
  check scalarString(con, "SELECT kind(1::BIGINT)") == "integer"
  check scalarString(con, "SELECT kind(1.5::DOUBLE)") == "double"

test "enum input and output":
  let con = newDatabase().connect()
  con.registerScalar(nextColor)
  con.registerScalar(colorName)
  check scalarString(con,
    "SELECT nextColor('green'::ENUM('red','green','blue'))::VARCHAR") == "blue"
  check scalarString(con,
    "SELECT nextColor('blue'::ENUM('red','green','blue'))::VARCHAR") == "red"
  check scalarString(con, "SELECT colorName()::VARCHAR") == "green"

test "decimal input and output with explicit width and scale":
  let con = newDatabase().connect()
  con.registerScalar(echoDecimal, decimalWidth = 10, decimalScale = 2)
  con.registerScalar(describeDecimal, decimalWidth = 10, decimalScale = 2)
  check scalarString(con,
    "SELECT echoDecimal(12.34::DECIMAL(10,2))::VARCHAR") == "12.34"
  check scalarString(con,
    "SELECT describeDecimal(12.34::DECIMAL(10,2))") == "12.34"

test "seq[int64] input and output, including empty":
  let con = newDatabase().connect()
  con.registerScalar(tally)
  con.registerScalar(revSeq)
  check scalarBig(con, "SELECT tally([10::BIGINT, 20, 30])") == 60
  check scalarBig(con, "SELECT tally([]::BIGINT[])") == 0
  check con.execute(
    "SELECT revSeq([1::BIGINT, 2, 3]) = [3::BIGINT, 2, 1]"
  ).scalar(DuckType.Boolean)
  check con.execute(
    "SELECT revSeq([]::BIGINT[]) = []::BIGINT[]"
  ).scalar(DuckType.Boolean)
  check con.execute(
    "SELECT bool_and(revSeq([i::BIGINT]) = [i::BIGINT]) FROM range(5) t(i)"
  ).scalar(DuckType.Boolean)

test "seq[int64] NULL propagation and Option support":
  let con = newDatabase().connect()
  con.registerScalar(tally)
  con.registerScalar(maybeRev)
  con.registerScalar(seqLenOpt)
  check con.execute(
    "SELECT tally(NULL::BIGINT[]) IS NULL").scalar(DuckType.Boolean)
  check con.execute(
    "SELECT maybeRev(NULL::BIGINT[]) IS NULL").scalar(DuckType.Boolean)
  check con.execute(
    "SELECT maybeRev([]::BIGINT[]) IS NULL").scalar(DuckType.Boolean)
  check con.execute(
    "SELECT maybeRev([1::BIGINT, 2]) = [2::BIGINT, 1]"
  ).scalar(DuckType.Boolean)
  check con.execute(
    "SELECT seqLenOpt(NULL::BIGINT[]) IS NULL").scalar(DuckType.Boolean)
  check scalarBig(con, "SELECT seqLenOpt([1::BIGINT, 2, 3])") == 3

test "object (STRUCT) input and output":
  let con = newDatabase().connect()
  con.registerScalar(movePoint)
  check scalarBig(con,
    "SELECT (movePoint({'x': 4::BIGINT, 'label': 'a'})).x") == 5
  check scalarString(con,
    "SELECT (movePoint({'x': 4::BIGINT, 'label': 'a'})).label") == "a!"
  check scalarBig(con,
    "SELECT sum((movePoint({'x': i::BIGINT, 'label': 'k'})).x)::BIGINT " &
    "FROM range(5) t(i)") == 15

test "object NULL handling, with and without Option":
  let con = newDatabase().connect()
  con.registerScalar(movePoint)
  con.registerScalar(retag)
  check con.execute(
    "SELECT movePoint(NULL::STRUCT(x BIGINT, label VARCHAR)) IS NULL"
  ).scalar(DuckType.Boolean)
  check scalarBig(con,
    "SELECT (retag({'id': 4::BIGINT, 'note': 'hi'})).id") == 5
  check scalarString(con,
    "SELECT (retag({'id': 4::BIGINT, 'note': 'hi'})).note") == "[hi]"
  check con.execute(
    "SELECT (retag({'id': 4::BIGINT, 'note': NULL::VARCHAR})).note IS NULL"
  ).scalar(DuckType.Boolean)

test "NULL handling with and without Option parameters/returns":
  let con = newDatabase().connect()
  con.registerScalar(nullPlain)
  con.registerScalar(nullOption)
  con.registerScalar(maybeNull)
  check con.execute(
    "SELECT nullPlain(NULL::BIGINT) IS NULL").scalar(DuckType.Boolean)
  check scalarBig(con, "SELECT nullOption(NULL::BIGINT)") == -1
  check scalarBig(con, "SELECT nullOption(10::BIGINT)") == 11
  check con.execute(
    "SELECT maybeNull(-1::BIGINT) IS NULL").scalar(DuckType.Boolean)
  check scalarBig(con, "SELECT maybeNull(7::BIGINT)") == 14

test "UDF over more than 5000 rows":
  let con = newDatabase().connect()
  con.registerScalar(addOne)
  check scalarBig(con,
    "SELECT sum(addOne(i::BIGINT))::BIGINT FROM range(6000) t(i)") == 18003000

type
  GapEnum = enum
    gapA = (1, "a"), gapB = (5, "b"), gapC = (9, "c")
  Labelled = object
    label {.sqlName: "lbl".}: string
    n: int64

proc nextGap(g: GapEnum): GapEnum =
  case g
  of gapA: gapB
  of gapB: gapC
  of gapC: gapA
proc makeLabelled(n: int64): Labelled = Labelled(label: "L" & $n, n: n)
proc showLabelled(x: Labelled): string = x.label & ":" & $x.n
proc joinAll(sep: string, parts: varargs[string]): string = parts.join(sep)

test "enum whose values have gaps":
  let con = newDatabase().connect()
  con.registerScalar(nextGap)
  check con.value(string,
    "SELECT string_agg(nextGap(g::ENUM('a', 'b', 'c'))::VARCHAR, '' ORDER BY g) " &
    "FROM (VALUES ('a'), ('b'), ('c')) t(g)") == "bca"

test "object fields renamed with sqlName":
  let con = newDatabase().connect()
  con.registerScalar(makeLabelled)
  con.registerScalar(showLabelled)
  check con.value(string, "SELECT makeLabelled(7).lbl") == "L7"
  check con.value(string, "SELECT showLabelled(makeLabelled(7))") == "L7:7"

test "varargs[string] parameter":
  let con = newDatabase().connect()
  con.registerScalar(joinAll)
  check con.value(string,
    "SELECT joinAll('-', 'a', 'bb', 'longer than twelve bytes')") ==
    "a-bb-longer than twelve bytes"

proc borrowedLen(s: DuckStringRef): int64 = s.len.int64
proc borrowedLenOr(s: Option[DuckStringRef]): int64 =
  if s.isSome: s.get.len.int64 else: -1

test "DuckStringRef parameters, plain and Option":
  let con = newDatabase().connect()
  con.registerScalar(borrowedLen)
  con.registerScalar(borrowedLenOr)
  check con.value(int64, "SELECT borrowedLen('abc')") == 3
  check con.value(int64, "SELECT borrowedLen('longer than twelve bytes')") == 24
  check con.value(int64, "SELECT count(borrowedLen(NULL::VARCHAR))") == 0
  check con.value(int64, "SELECT borrowedLenOr('abc')") == 3
  check con.value(int64, "SELECT borrowedLenOr(NULL::VARCHAR)") == -1
