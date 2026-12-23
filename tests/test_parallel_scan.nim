import std/[options, strutils]
import unittest2
import ../src/nimdrake

const
  TotalRows = 1_000_000
  MorselRows = 122_880

type
  Color = enum red, green, blue

  Row = object
    id: int64
    score: float64
    label: string
    maybe: Option[int64]
    color: Color

  PairRow = object
    id: int64
    label: string

proc makeRows(n: int): seq[Row] =
  result = newSeq[Row](n)
  for i in 0 ..< n:
    result[i] = Row(
      id: int64(i),
      score: float64(i mod 100) / 8.0,
      label: "row" & $i,
      maybe: if i mod 3 == 0: none(int64) else: some(int64(i) * 2),
      color: Color(i mod 3),
    )

proc makePairs(n: int): seq[PairRow] =
  result = newSeq[PairRow](n)
  for i in 0 ..< n:
    result[i] = PairRow(id: int64(i), label: "row" & $i)

proc ids(con: Connection, sql: string): seq[int64] =
  for chunk in con.execute(sql):
    result.add chunk.bindAs(0, DuckType.BigInt).toSeq

proc expectOrderedId(con: Connection, sql: string, n: int) =
  let got = con.ids(sql)
  check got.len == n
  for i in 0 ..< n:
    if got[i] != int64(i):
      check got[i] == int64(i)
      break

test "1M rows at 1 and 8 threads match Nim aggregates and preserve order":
  let data = makeRows(TotalRows)
  var expSumId = 0'i64
  var expSumScore = 0.0
  var expSumMaybe = 0'i64
  var expCountMaybe = 0'i64
  var expGreen = 0'i64
  var expRed = 0'i64
  var expMinLabel = data[0].label
  var expMaxLabel = data[0].label
  for row in data:
    expSumId += row.id
    expSumScore += row.score
    if row.maybe.isSome:
      expSumMaybe += row.maybe.get
      inc expCountMaybe
    if row.color == green: inc expGreen
    if row.color == red: inc expRed
    if row.label < expMinLabel: expMinLabel = row.label
    if row.label > expMaxLabel: expMaxLabel = row.label

  let con = newDatabase().connect()
  con.register(data, name = "big")

  for threads in [1, 8]:
    con.execute("SET threads = " & $threads)
    let agg = con.execute("""
      SELECT count(*), sum(id)::BIGINT, sum(score), sum(maybe)::BIGINT,
             count(maybe), min(label), max(label),
             count(*) FILTER (WHERE color = 'green'),
             count(*) FILTER (WHERE color = 'red')
      FROM big
    """)
    var counts: array[9, int64]
    var sumScore: float64
    var minLabel, maxLabel: string
    for chunk in agg:
      counts[0] = chunk.bindAs(0, DuckType.BigInt)[0]
      counts[1] = chunk.bindAs(1, DuckType.BigInt)[0]
      sumScore = chunk.bindAs(2, DuckType.Double)[0]
      counts[3] = chunk.bindAs(3, DuckType.BigInt)[0]
      counts[4] = chunk.bindAs(4, DuckType.BigInt)[0]
      minLabel = chunk.bindAs(5, DuckType.Varchar)[0]
      maxLabel = chunk.bindAs(6, DuckType.Varchar)[0]
      counts[7] = chunk.bindAs(7, DuckType.BigInt)[0]
      counts[8] = chunk.bindAs(8, DuckType.BigInt)[0]
    check counts[0] == TotalRows.int64
    check counts[1] == expSumId
    check sumScore == expSumScore
    check counts[3] == expSumMaybe
    check counts[4] == expCountMaybe
    check minLabel == expMinLabel
    check maxLabel == expMaxLabel
    check counts[7] == expGreen
    check counts[8] == expRed

  for threads in [1, 8]:
    con.execute("SET threads = " & $threads)
    for _ in 0 ..< 3:
      con.expectOrderedId("SELECT * FROM big", TotalRows)
      con.expectOrderedId("SELECT id FROM big", TotalRows)

  con.execute("SET threads = 8")
  con.execute("CREATE TABLE copied AS SELECT * FROM big")
  con.execute("SET threads = 1")
  con.expectOrderedId("SELECT id FROM copied", TotalRows)

test "LIMIT, empty, single row, exact morsel multiple and projection":
  let con = newDatabase().connect()
  con.execute("SET threads = 8")

  let empty: seq[PairRow] = @[]
  con.register(empty, name = "empty_t")
  check con.execute("SELECT count(*) FROM empty_t").scalar(DuckType.BigInt) == 0
  check con.ids("SELECT id FROM empty_t").len == 0

  let one = @[PairRow(id: 42, label: "only")]
  con.register(one, name = "one_t")
  check con.ids("SELECT id FROM one_t") == @[42'i64]
  check con.execute("SELECT count(*) FROM one_t").scalar(DuckType.BigInt) == 1

  let exact = makePairs(2 * MorselRows)
  con.register(exact, name = "exact_t")
  con.expectOrderedId("SELECT id FROM exact_t", 2 * MorselRows)

  con.register(makePairs(300_000), name = "limit_t")
  let limited = con.ids("SELECT id FROM limit_t LIMIT 5")
  check limited == @[0'i64, 1, 2, 3, 4]

  # Projection pushdown changes which source columns each worker fills.
  let projected = con.execute("SELECT label, id FROM exact_t")
  var rows = 0
  for chunk in projected:
    let labels = chunk.bindAs(0, DuckType.Varchar)
    let ids = chunk.bindAs(1, DuckType.BigInt)
    for i in 0 ..< chunk.len:
      doAssert labels[i] == "row" & $ids[i]
      inc rows
  check rows == 2 * MorselRows

test "self-join over a parallel scan":
  let con = newDatabase().connect()
  con.execute("SET threads = 8")
  let n = 2 * MorselRows
  con.register(makePairs(n), name = "join_t")
  check con.execute(
    "SELECT count(*) FROM join_t a JOIN join_t b ON a.id = b.id"
  ).scalar(DuckType.BigInt) == n.int64

# ---------------------------------------------------------------------------
# Custom sources stay single-threaded; filler exceptions surface as SQL errors.
# ---------------------------------------------------------------------------

type
  ThrowingSource = ref object
    columns: seq[Column]

proc columns(s: ThrowingSource): seq[Column] = s.columns

proc cardinality(s: ThrowingSource): Cardinality = knownCardinality(4)

proc newFiller(s: ThrowingSource): FillFn =
  result = proc(chunk: duckdb_data_chunk): int {.closure, gcsafe.} =
    raise newException(ValueError, "filler exploded")

test "exception in filler is reported as OperationError":
  let con = newDatabase().connect()
  con.execute("SET threads = 8")
  let src = ThrowingSource(columns: @[newColumn("x", newLogicalType(DuckType.BigInt))])
  con.register(src, name = "boom")
  expect(OperationError):
    discard con.execute("SELECT * FROM boom")
