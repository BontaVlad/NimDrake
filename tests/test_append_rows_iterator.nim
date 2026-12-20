# Regression: `appendRows` with a closure iterator must compile in a module
# that does not import `std/sequtils` (the generic body used to call
# `items(rows)`, which only sequtils provides for first-class iterators).
# Keep this file free of any sequtils import.
import unittest2
import ../src/nimdrake

type Item = tuple[id: int64, name: string]

iterator makeItems(): Item {.closure.} =
  for i in 1 .. 3:
    yield (int64(i), "item" & $i)

suite "appendRows from a closure iterator":
  test "rows are appended without importing sequtils":
    let con = newDatabase().connect()
    con.execute("CREATE TABLE item (id BIGINT, name VARCHAR)")
    con.appendRows("item", makeItems)
    check con.execute("SELECT count(*) FROM item").scalar(DuckType.BigInt) == 3
    check con.execute("SELECT name FROM item WHERE id = 2").scalar(DuckType.Varchar) == "item2"
