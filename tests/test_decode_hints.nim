## decodesColumnwise / columnwiseBlocker (and -d:nimdrakeDecodeHints): which types typed fetch decodes a
## column at a time.
import std/[options, strutils, tables, times]
import unittest2
import ../src/nimdrake

type
  Color = enum red, green, blue
  Flat = object
    id: int64
    name: string
    price: float64
  Mixed = object
    id: int64
    day: Option[DateTime]
    color: Color
    note: Option[string]
  WithList = object
    id: int64
    tags: seq[string]
  WithTable = object
    id: int64
    attrs: tables.Table[string, int64]
  Inner = object
    a: int64
  Nested = object
    id: int64
    inner: Inner

suite "decode hints: decodesColumnwise":
  test "flat, enum, DateTime and Option fields decode a column at a time":
    check decodesColumnwise(Flat)
    check decodesColumnwise(Mixed)
    check columnwiseBlocker[Flat]() == ""
    static:
      doAssert decodesColumnwise(Flat)
      doAssert decodesColumnwise(Mixed)

  test "the blocker names the first field that prevents it":
    check not decodesColumnwise(WithList)
    check "tags" in columnwiseBlocker[WithList]()
    check "seq[string]" in columnwiseBlocker[WithList]()
    check not decodesColumnwise(WithTable)
    check "attrs" in columnwiseBlocker[WithTable]()
    check not decodesColumnwise(Nested)
    check "inner" in columnwiseBlocker[Nested]()

  test "tuples decode a row at a time":
    check not decodesColumnwise((int64, string))
    check "tuple" in columnwiseBlocker[(int64, string)]()

  test "both paths decode the same values":
    let con = newDatabase().connect()
    con.execute("""CREATE TABLE t AS SELECT range::BIGINT AS id,
      'n' || range AS name, (range * 1.5)::DOUBLE AS price,
      [range::VARCHAR] AS tags FROM range(5000)""")
    let flat = con.all(Flat, "SELECT id, name, price FROM t ORDER BY id")
    let listed = con.all(WithList, "SELECT id, tags FROM t ORDER BY id")
    check flat.len == 5000 and listed.len == 5000
    check flat[4999].name == "n4999"
    check listed[4999].tags == @["4999"]
