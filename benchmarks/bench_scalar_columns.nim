import criterion
import ../src/nimdrake
import ./[config, tools]

const
  Rows = 5_000_000
  ExpectedMul = 3'i64 * (Rows.int64 - 1) * Rows.int64 div 2
  # len("name_") + digit length averages 6.9 across i % 100, plus the 'x'.
  ExpectedConcat = (50_000'i64 * (10 * 6 + 90 * 7)) + Rows.int64

proc rowMul(x: int64): int64 = x * 3

proc rowConcat(s: string): string = s & "x"

proc colMul(x: Vector[DuckType.BigInt],
            result: var Vector[DuckType.BigInt]) =
  for i in 0 ..< result.len:
    result.rawData[i] = x.rawData[i] * 3

proc colConcat(s: Vector[DuckType.Varchar],
               result: var Vector[DuckType.Varchar]) =
  var buf: array[16, char]
  for i in 0 ..< result.len:
    let r = s.borrow(i)
    let ln = r.len
    if ln > 0:
      copyMem(addr buf[0], r.data, ln)
    buf[ln] = 'x'
    result.setString(i, addr buf[0], ln + 1)

let conn = newDatabase().connect()
conn.execute("""
  CREATE TABLE bench AS
  SELECT i::BIGINT AS x, 'name_' || (i % 100)::VARCHAR AS name
  FROM range(""" & $Rows & """) t(i)
""")
conn.registerScalar("rowMul", rowMul)
conn.registerScalar("rowConcat", rowConcat)
conn.registerScalarColumns("colMul", colMul)
conn.registerScalarColumns("colConcat", colConcat)

proc scalarSum(sql: string, expected: int64) =
  var total = 0'i64
  for chunk in conn.execute(sql):
    total = chunk.vector(0).bindAs(DuckType.BigInt)[0]
  doAssert total == expected, "unexpected benchmark result: " & $total

proc rowMulCase() =
  scalarSum("SELECT sum(rowMul(x))::BIGINT FROM bench", ExpectedMul)

proc colMulCase() =
  scalarSum("SELECT sum(colMul(x))::BIGINT FROM bench", ExpectedMul)

proc builtinMulCase() =
  scalarSum("SELECT sum(x * 3)::BIGINT FROM bench", ExpectedMul)

proc rowConcatCase() =
  scalarSum("SELECT sum(length(rowConcat(name)))::BIGINT FROM bench",
            ExpectedConcat)

proc colConcatCase() =
  scalarSum("SELECT sum(length(colConcat(name)))::BIGINT FROM bench",
            ExpectedConcat)

proc builtinConcatCase() =
  scalarSum("SELECT sum(length(name || 'x'))::BIGINT FROM bench",
            ExpectedConcat)

proc runProfile(options: ProfileOptions) =
  case options.caseName
  of "row_mul": repeatProfile(options, rowMulCase)
  of "col_mul": repeatProfile(options, colMulCase)
  of "builtin_mul": repeatProfile(options, builtinMulCase)
  of "row_concat": repeatProfile(options, rowConcatCase)
  of "col_concat": repeatProfile(options, colConcatCase)
  of "builtin_concat": repeatProfile(options, builtinConcatCase)
  else:
    raise newException(ValueError,
      "unknown scalar columns profile case: " & options.caseName)

let options = profileOptions()
if profilingRequested(options):
  runProfile(options)
else:
  let cfg = benchmarkConfig()
  benchmark cfg:
    proc benchmarkRowMul() {.measure.} = rowMulCase()
    proc benchmarkColMul() {.measure.} = colMulCase()
    proc benchmarkBuiltinMul() {.measure.} = builtinMulCase()
    proc benchmarkRowConcat() {.measure.} = rowConcatCase()
    proc benchmarkColConcat() {.measure.} = colConcatCase()
    proc benchmarkBuiltinConcat() {.measure.} = builtinConcatCase()
