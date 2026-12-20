import unittest2
import std/options
import std/tables as tbl
import ../src/nimdrake

proc describeTypes(con: Connection, table: string): seq[(string, string)] =
  for chunk in con.execute("DESCRIBE " & quoteIdent(table)):
    let names = chunk.bindAs(0, DuckType.Varchar)
    let types = chunk.bindAs(1, DuckType.Varchar)
    for i in 0 ..< chunk.len:
      result.add((names[i], types[i]))

type
  NestedMap = object
    inner: tbl.Table[string, int32]
    label: string

  Invoice = object
    id: int64
    amount {.duckDecimal(10, 2).}: DecimalType
    fee: DecimalType
    rates {.duckDecimal(6, 4).}: seq[DecimalType]
    tip {.duckDecimal(8, 2).}: Option[DecimalType]
    tags: tbl.Table[string, int32]
    ordered: tbl.OrderedTable[string, int32]
    nested: NestedMap

suite "DDL type mapping — DecimalType and tables":

  test "standalone sqlTypeFor and logicalTypeFor":
    check sqlTypeFor(DecimalType) == "DECIMAL(18,3)"
    check sqlTypeFor(seq[DecimalType]) == "DECIMAL(18,3)[]"
    check sqlTypeFor(Option[DecimalType]) == "DECIMAL(18,3)"
    check sqlTypeFor(tbl.Table[string, int32]) == "MAP(VARCHAR, INTEGER)"
    check sqlTypeFor(tbl.OrderedTable[string, int32]) == "MAP(VARCHAR, INTEGER)"
    check sqlTypeFor(seq[tbl.Table[string, int32]]) == "MAP(VARCHAR, INTEGER)[]"

    let dec = logicalTypeFor(DecimalType)
    check dec.toDuckType == DuckType.Decimal
    let map = logicalTypeFor(tbl.Table[string, int32])
    check map.toDuckType == DuckType.Map

  test "createTable maps DecimalType and Table fields to DECIMAL and MAP":
    let con = newDatabase().connect()
    con.createTable("invoice", Invoice)
    var types: seq[(string, string)] = @[]
    for chunk in con.execute("DESCRIBE invoice"):
      let names = chunk.bindAs(0, DuckType.Varchar)
      let kinds = chunk.bindAs(1, DuckType.Varchar)
      for i in 0 ..< chunk.len:
        types.add((names[i], kinds[i]))
    var got = initTable[string, string]()
    for (name, kind) in types:
      got[name] = kind
    check got["id"] == "BIGINT"
    check got["amount"] == "DECIMAL(10,2)"
    check got["fee"] == "DECIMAL(18,3)"
    check got["rates"] == "DECIMAL(6,4)[]"
    check got["tip"] == "DECIMAL(8,2)"
    check got["tags"] == "MAP(VARCHAR, INTEGER)"
    check got["ordered"] == "MAP(VARCHAR, INTEGER)"
    check got["nested"] == "STRUCT(\"inner\" MAP(VARCHAR, INTEGER), \"label\" VARCHAR)"

  test "createTable and createType accept nested maps":
    let con = newDatabase().connect()
    con.createTable("nested_maps", NestedMap)
    let desc = describeTypes(con, "nested_maps")
    check desc[0][1] == "MAP(VARCHAR, INTEGER)"
    check desc[1][1] == "VARCHAR"

    let lt = con.createType(Invoice, "invoice_t", orReplace = true)
    check lt.toDuckType == DuckType.Struct
    let found = con.execute("""
      SELECT count(*) FROM duckdb_types() WHERE type_name = 'invoice_t'
    """).scalar(DuckType.BigInt)
    check found == 1'i64

    let decLt = con.createType(DecimalType, "dec_default", orReplace = true)
    check decLt.toDuckType == DuckType.Decimal

    let mapLt = con.createType(tbl.Table[string, int32], "str_int_map",
      orReplace = true)
    check mapLt.toDuckType == DuckType.Map

  test "full round trip with annotated decimals and tables":
    let con = newDatabase().connect()
    con.createTable("invoice_rt", Invoice)
    var tags = initTable[string, int32]()
    tags["rush"] = 1
    tags["gift"] = 2
    var ordered = initOrderedTable[string, int32]()
    var nestedInner = initTable[string, int32]()
    nestedInner["k"] = 7
    ordered["first"] = 10
    ordered["second"] = 20
    con.appendRows("invoice_rt", @[
      Invoice(
        id: 1,
        amount: newDecimal("12.34"),
        fee: newDecimal("1.5"),
        rates: @[newDecimal("0.1250"), newDecimal("0.5000")],
        tip: some(newDecimal("2.50")),
        tags: tags,
        ordered: ordered,
        nested: NestedMap(
          inner: nestedInner,
          label: "n1",
        ),
      ),
      Invoice(
        id: 2,
        amount: newDecimal("-0.55"),
        fee: newDecimal("2.000"),
        rates: @[],
        tip: none(DecimalType),
        tags: initTable[string, int32](),
        ordered: initOrderedTable[string, int32](),
        nested: NestedMap(inner: initTable[string, int32](), label: "n2"),
      ),
    ])
    let rows = con.execute("SELECT * FROM invoice_rt ORDER BY id").toSeq(Invoice)
    check rows.len == 2
    check rows[0].id == 1
    check $rows[0].amount == "12.34"
    check $rows[0].fee == "1.500"
    check rows[0].rates.len == 2
    check $rows[0].rates[0] == "0.1250"
    check $rows[0].rates[1] == "0.5000"
    check rows[0].tip == some(newDecimal("2.50"))
    check rows[0].tags == tags
    check rows[0].ordered.len == 2
    check rows[0].ordered["first"] == 10'i32
    check rows[0].ordered["second"] == 20'i32
    check rows[0].nested.inner["k"] == 7'i32
    check rows[0].nested.label == "n1"
    check rows[1].tip.isNone
    check rows[1].tags.len == 0
    check rows[1].rates.len == 0

    check con.execute(
      "SELECT nested.inner['k'] FROM invoice_rt WHERE id = 1"
    ).scalar(DuckType.Integer) == 7'i32

  test "duckDecimal pragma validation is compile-time":
    type BadWidth = object
      d {.duckDecimal(0, 0).}: DecimalType
    type BadScale = object
      d {.duckDecimal(10, 11).}: DecimalType
    type BadWidthHigh = object
      d {.duckDecimal(39, 2).}: DecimalType
    type BadNegativeScale = object
      d {.duckDecimal(10, -1).}: DecimalType
    type PragmaOnNonDecimal = object
      d {.duckDecimal(10, 2).}: int32
    type PragmaInsideSeq = object
      d {.duckDecimal(10, 2).}: seq[int32]
    check not compiles(sqlTypeFor(BadWidth))
    check not compiles(sqlTypeFor(BadScale))
    check not compiles(sqlTypeFor(BadWidthHigh))
    check not compiles(sqlTypeFor(BadNegativeScale))
    check not compiles(sqlTypeFor(PragmaOnNonDecimal))
    check not compiles(sqlTypeFor(PragmaInsideSeq))
    check not compiles(createTable(newDatabase().connect(), "bad",
      PragmaOnNonDecimal))
