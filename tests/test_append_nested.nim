import unittest2
import std/[options, strutils]
import std/tables as tbl
import ../src/nimdrake

type
  Address = object
    city: string
    zip: int32

  WideAddress = object
    city: string
    zip: int64

  Item = object
    sku: string
    qty: int32

  FullRow = object
    id: int64
    nums: seq[int64]
    tags: seq[string]
    address: Address
    pair: (int32, string)
    maybe: Option[seq[int64]]
    empty: seq[int64]

  PriceRow = object
    id: int64
    price: DecimalType

  ItemList = object
    items: seq[Item]

  DecList = object
    xs: seq[DecimalType]

  MapRow = object
    id: int64
    attrs: tbl.Table[string, int32]

  OrderedMapRow = object
    id: int64
    attrs: tbl.OrderedTable[string, int32]

  CastRow = object
    id: int64
    nums: seq[int64]
    address: WideAddress

  ScalarRow = object
    id: int64
    name: string
    score: Option[float64]

  TupleRow = object
    id: int64
    tags: seq[string]
    address: Address

  ReorderedAddress = object
    zip: int32
    city: string

  CasedAddress = object
    CITY: string
    Zip: int32

  PartialAddress = object
    city: string

  ExtraAddress = object
    city: string
    zip: int32
    note: string

  ReorderedRow = object
    id: int64
    address: ReorderedAddress

  CasedRow = object
    id: int64
    address: CasedAddress

  PartialRow = object
    id: int64
    address: PartialAddress

  ExtraRow = object
    id: int64
    address: ExtraAddress

  ReorderedItemList = object
    id: int64
    items: seq[ReorderedAddress]

  MapStructRow = object
    id: int64
    attrs: tbl.Table[string, ReorderedAddress]

suite "appendRows with nested fields":

  test "createTable + appendRows + toSeq round trip":
    let con = newDatabase().connect()
    con.createTable("full_rows", FullRow)
    let input = @[
      FullRow(
        id: 1,
        nums: @[10'i64, 20, 30],
        tags: @["a", "b"],
        address: Address(city: "Paris", zip: 75001),
        pair: (7'i32, "seven"),
        maybe: some(@[1'i64, 2]),
        empty: @[],
      ),
      FullRow(
        id: 2,
        nums: @[],
        tags: @["c"],
        address: Address(city: "Rome", zip: 100),
        pair: (8'i32, "eight"),
        maybe: none(seq[int64]),
        empty: @[99'i64],
      ),
    ]
    con.appendRows("full_rows", input)
    let decoded = con.execute("SELECT * FROM full_rows ORDER BY id").toSeq(FullRow)
    check decoded.len == 2
    check decoded[0].id == 1
    check decoded[0].nums == @[10'i64, 20, 30]
    check decoded[0].tags == @["a", "b"]
    check decoded[0].address.city == "Paris"
    check decoded[0].address.zip == 75001
    check decoded[0].pair == (7'i32, "seven")
    check decoded[0].maybe == some(@[1'i64, 2])
    check decoded[0].empty.len == 0
    check decoded[1].nums.len == 0
    check decoded[1].tags == @["c"]
    check decoded[1].address.city == "Rome"
    check decoded[1].pair == (8'i32, "eight")
    check decoded[1].maybe.isNone
    check decoded[1].empty == @[99'i64]

  test "DecimalType appends into DECIMAL(10, 2)":
    let con = newDatabase().connect()
    con.execute("CREATE TABLE price_rows (id BIGINT, price DECIMAL(10, 2))")
    con.appendRows("price_rows", @[
      PriceRow(id: 1, price: newDecimal("12.34")),
      PriceRow(id: 2, price: newDecimal("-0.555")),
    ])
    let decoded = con.execute("SELECT * FROM price_rows ORDER BY id").toSeq(PriceRow)
    check decoded.len == 2
    check decoded[0].id == 1
    check $decoded[0].price == "12.34"
    check decoded[1].id == 2
    check $decoded[1].price == "-0.56"

  test "LIST of STRUCT round trip":
    let con = newDatabase().connect()
    con.createTable("item_lists", ItemList)
    con.appendRows("item_lists", @[
      ItemList(items: @[Item(sku: "A1", qty: 2), Item(sku: "B2", qty: 5)])
    ])
    # struct_mapping does not decode seq[object]; verify through SQL instead.
    check con.execute(
      "SELECT items[1].sku FROM item_lists").scalar(DuckType.Varchar) == "A1"
    check con.execute(
      "SELECT items[2].qty FROM item_lists").scalar(DuckType.Integer) == 5'i32

  test "Table field appends as MAP":
    let con = newDatabase().connect()
    con.execute("CREATE TABLE map_rows (id BIGINT, attrs MAP(VARCHAR, INTEGER))")
    var attrs = tbl.initTable[string, int32]()
    attrs["a"] = 1
    attrs["b"] = 2
    con.appendRows("map_rows", @[MapRow(id: 1, attrs: attrs)])
    check con.execute(
      "SELECT attrs['a'] FROM map_rows WHERE id = 1").scalar(DuckType.Integer) == 1'i32
    check con.execute(
      "SELECT attrs['b'] FROM map_rows WHERE id = 1").scalar(DuckType.Integer) == 2'i32
    check con.execute(
      "SELECT cardinality(attrs)::BIGINT FROM map_rows WHERE id = 1").scalar(DuckType.BigInt) == 2'i64

  test "OrderedTable field appends as MAP":
    let con = newDatabase().connect()
    con.execute("CREATE TABLE omap_rows (id BIGINT, attrs MAP(VARCHAR, INTEGER))")
    var attrs = tbl.initOrderedTable[string, int32]()
    attrs["x"] = 10
    attrs["y"] = 20
    con.appendRows("omap_rows", @[OrderedMapRow(id: 1, attrs: attrs)])
    check con.execute(
      "SELECT attrs['x'] FROM omap_rows WHERE id = 1").scalar(DuckType.Integer) == 10'i32
    check con.execute(
      "SELECT attrs['y'] FROM omap_rows WHERE id = 1").scalar(DuckType.Integer) == 20'i32

  test "empty map field appends":
    let con = newDatabase().connect()
    con.execute("CREATE TABLE map_empty (id BIGINT, attrs MAP(VARCHAR, INTEGER))")
    var attrs = tbl.initTable[string, int32]()
    con.appendRows("map_empty", @[MapRow(id: 1, attrs: attrs)])
    check con.execute(
      "SELECT cardinality(attrs)::BIGINT FROM map_empty WHERE id = 1").scalar(DuckType.BigInt) == 0'i64

  test "tuple rows with nested field":
    let con = newDatabase().connect()
    con.execute("""
      CREATE TABLE tuple_rows (
        id BIGINT,
        tags VARCHAR[],
        address STRUCT(city VARCHAR, zip INTEGER)
      )
    """)
    con.appendRows("tuple_rows", @[
      (1'i64, @["x", "y"], Address(city: "Oslo", zip: 1'i32)),
      (2'i64, newSeq[string](), Address(city: "Bergen", zip: 2'i32)),
    ])
    check con.execute(
      "SELECT tags[2] FROM tuple_rows WHERE id = 1").scalar(DuckType.Varchar) == "y"
    check con.execute(
      "SELECT address.city FROM tuple_rows WHERE id = 2").scalar(DuckType.Varchar) == "Bergen"
    check con.execute(
      "SELECT len(tags) FROM tuple_rows WHERE id = 2").scalar(DuckType.BigInt) == 0'i64

  test "iterator overload with nested field":
    let con = newDatabase().connect()
    con.createTable("iter_rows", TupleRow)
    iterator generated(): TupleRow {.closure.} =
      for i in 1 .. 3:
        yield TupleRow(id: int64(i), tags: @["t" & $i],
          address: Address(city: "City" & $i, zip: int32(i)))
    con.appendRows("iter_rows", generated)
    check con.execute("SELECT count(*) FROM iter_rows").scalar(DuckType.BigInt) == 3'i64
    check con.execute(
      "SELECT address.city FROM iter_rows WHERE id = 2").scalar(DuckType.Varchar) == "City2"
    check con.execute(
      "SELECT tags[1] FROM iter_rows WHERE id = 3").scalar(DuckType.Varchar) == "t3"

  test "callback overload with nested field":
    let con = newDatabase().connect()
    con.createTable("cb_rows", TupleRow)
    con.appendRows("cb_rows",
      proc(emit: proc(row: TupleRow) {.closure.}) {.closure.} =
        for i in 1 .. 2:
          emit(TupleRow(id: int64(i), tags: @["c" & $i],
            address: Address(city: "Town" & $i, zip: int32(i)))))
    check con.execute("SELECT count(*) FROM cb_rows").scalar(DuckType.BigInt) == 2'i64
    check con.execute(
      "SELECT address.city FROM cb_rows WHERE id = 1").scalar(DuckType.Varchar) == "Town1"
    check con.execute(
      "SELECT tags[1] FROM cb_rows WHERE id = 2").scalar(DuckType.Varchar) == "c2"

  test "manual appender appends DecimalType into DECIMAL columns":
    let con = newDatabase().connect()
    con.execute("CREATE TABLE d10 (id INTEGER, p DECIMAL(10, 2))")
    con.execute("CREATE TABLE d38 (id INTEGER, p DECIMAL(38, 10))")

    var app10 = con.newAppender("d10")
    app10.append(1'i32)
    app10.append(newDecimal("12.345"))       # rounded to 12.35
    app10.endRow()
    app10.append(2'i32)
    app10.append(newDecimal("-12.345"))      # rounded to -12.35
    app10.endRow()
    app10.close()
    check con.execute(
      "SELECT p::VARCHAR FROM d10 WHERE id = 1").scalar(DuckType.Varchar) == "12.35"
    check con.execute(
      "SELECT p::VARCHAR FROM d10 WHERE id = 2").scalar(DuckType.Varchar) == "-12.35"

    var app38 = con.newAppender("d38")
    app38.append(1'i32)
    app38.append(newDecimal("12345678901234567890.1234567890"))
    app38.endRow()
    app38.append(2'i32)
    app38.append(newDecimal("-0.0000000001"))
    app38.endRow()
    app38.close()
    check con.execute(
      "SELECT p::VARCHAR FROM d38 WHERE id = 1").scalar(DuckType.Varchar) ==
        "12345678901234567890.1234567890"
    check con.execute(
      "SELECT p::VARCHAR FROM d38 WHERE id = 2").scalar(DuckType.Varchar) ==
        "-0.0000000001"

  test "nested seq[DecimalType] uses schema-aware path":
    let con = newDatabase().connect()
    con.execute("CREATE TABLE dec_list (xs DECIMAL(10, 2)[])")
    con.appendRows("dec_list", @[
      DecList(xs: @[newDecimal("12.345"), newDecimal("-0.555")])
    ])
    check con.execute(
      "SELECT xs[1]::VARCHAR FROM dec_list").scalar(DuckType.Varchar) == "12.35"
    check con.execute(
      "SELECT xs[2]::VARCHAR FROM dec_list").scalar(DuckType.Varchar) == "-0.56"

  test "Option[DecimalType] none appends NULL":
    let con = newDatabase().connect()
    con.execute("CREATE TABLE opt_dec (id INTEGER, p DECIMAL(10, 2))")
    let present: Option[DecimalType] = some(newDecimal("1.25"))
    let absent: Option[DecimalType] = none(DecimalType)
    var app = con.newAppender("opt_dec")
    app.append(1'i32)
    app.append(present)
    app.endRow()
    app.append(2'i32)
    app.append(absent)
    app.endRow()
    app.close()
    check con.execute(
      "SELECT p::VARCHAR FROM opt_dec WHERE id = 1").scalar(DuckType.Varchar) == "1.25"
    check con.execute(
      "SELECT count(*) FROM opt_dec WHERE id = 2 AND p IS NULL").scalar(DuckType.BigInt) == 1'i64

  test "seq[int64] casts into INTEGER[] and nested struct casts to INTEGER":
    let con = newDatabase().connect()
    con.execute("""
      CREATE TABLE cast_rows (
        id BIGINT,
        nums INTEGER[],
        address STRUCT(city VARCHAR, zip INTEGER)
      )
    """)
    con.appendRows("cast_rows", @[
      CastRow(id: 1, nums: @[1'i64, 2, 3],
        address: WideAddress(city: "Madrid", zip: 28001'i64))
    ])
    check con.execute(
      "SELECT nums[2] FROM cast_rows").scalar(DuckType.Integer) == 2'i32
    check con.execute(
      "SELECT address.zip FROM cast_rows").scalar(DuckType.Integer) == 28001'i32

  test "STRUCT fields match by name regardless of order":
    let con = newDatabase().connect()
    con.execute("""
      CREATE TABLE reordered_rows (
        id BIGINT,
        address STRUCT(city VARCHAR, zip INTEGER)
      )
    """)
    con.appendRows("reordered_rows", @[
      ReorderedRow(id: 1,
        address: ReorderedAddress(zip: 75001'i32, city: "Paris"))
    ])
    check con.execute(
      "SELECT address.city FROM reordered_rows").scalar(DuckType.Varchar) == "Paris"
    check con.execute(
      "SELECT address.zip FROM reordered_rows").scalar(DuckType.Integer) == 75001'i32

  test "STRUCT field matching is case-insensitive":
    let con = newDatabase().connect()
    con.execute("""
      CREATE TABLE cased_rows (
        id BIGINT,
        address STRUCT(city VARCHAR, zip INTEGER)
      )
    """)
    con.appendRows("cased_rows", @[
      CasedRow(id: 1, address: CasedAddress(CITY: "Oslo", Zip: 1'i32))
    ])
    check con.execute(
      "SELECT address.city FROM cased_rows").scalar(DuckType.Varchar) == "Oslo"
    check con.execute(
      "SELECT address.zip FROM cased_rows").scalar(DuckType.Integer) == 1'i32

  test "missing STRUCT field becomes a NULL child":
    let con = newDatabase().connect()
    con.execute("""
      CREATE TABLE partial_rows (
        id BIGINT,
        address STRUCT(city VARCHAR, zip INTEGER)
      )
    """)
    con.appendRows("partial_rows", @[
      PartialRow(id: 1, address: PartialAddress(city: "Rome"))
    ])
    check con.execute(
      "SELECT address.city FROM partial_rows").scalar(DuckType.Varchar) == "Rome"
    check con.execute(
      "SELECT address.zip IS NULL FROM partial_rows").scalar(DuckType.Boolean)

  test "extra STRUCT field raises ValueError naming the field":
    let con = newDatabase().connect()
    con.execute("""
      CREATE TABLE extra_rows (
        id BIGINT,
        address STRUCT(city VARCHAR, zip INTEGER)
      )
    """)
    var message = ""
    try:
      con.appendRows("extra_rows", @[
        ExtraRow(id: 1,
          address: ExtraAddress(city: "Rome", zip: 2'i32, note: "extra"))
      ])
    except ValueError as e:
      message = e.msg
    check "note" in message
    check con.execute(
      "SELECT count(*) FROM extra_rows").scalar(DuckType.BigInt) == 0'i64

  test "LIST of reordered STRUCTs matches by name":
    let con = newDatabase().connect()
    con.execute("""
      CREATE TABLE reordered_lists (
        id BIGINT,
        items STRUCT(city VARCHAR, zip INTEGER)[]
      )
    """)
    con.appendRows("reordered_lists", @[
      ReorderedItemList(id: 1, items: @[
        ReorderedAddress(zip: 10'i32, city: "A"),
        ReorderedAddress(zip: 20'i32, city: "B"),
      ])
    ])
    check con.execute(
      "SELECT items[1].city FROM reordered_lists").scalar(DuckType.Varchar) == "A"
    check con.execute(
      "SELECT items[2].city FROM reordered_lists").scalar(DuckType.Varchar) == "B"
    check con.execute(
      "SELECT items[2].zip FROM reordered_lists").scalar(DuckType.Integer) == 20'i32

  test "MAP values with reordered STRUCTs match by name":
    let con = newDatabase().connect()
    con.execute("""
      CREATE TABLE map_struct_rows (
        id BIGINT,
        attrs MAP(VARCHAR, STRUCT(city VARCHAR, zip INTEGER))
      )
    """)
    var attrs = tbl.initTable[string, ReorderedAddress]()
    attrs["home"] = ReorderedAddress(zip: 7'i32, city: "Lima")
    con.appendRows("map_struct_rows", @[
      MapStructRow(id: 1, attrs: attrs)
    ])
    check con.execute(
      "SELECT attrs['home'].city FROM map_struct_rows").scalar(DuckType.Varchar) == "Lima"
    check con.execute(
      "SELECT attrs['home'].zip FROM map_struct_rows").scalar(DuckType.Integer) == 7'i32

  test "scalar-only rows still work":
    let con = newDatabase().connect()
    con.createTable("scalar_rows", ScalarRow)
    con.appendRows("scalar_rows", @[
      ScalarRow(id: 1, name: "ann", score: some(9.5)),
      ScalarRow(id: 2, name: "bob", score: none(float64)),
    ])
    let decoded = con.execute("SELECT * FROM scalar_rows ORDER BY id").toSeq(ScalarRow)
    check decoded.len == 2
    check decoded[0].id == 1
    check decoded[0].name == "ann"
    check decoded[0].score == some(9.5)
    check decoded[1].score.isNone
