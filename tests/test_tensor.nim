import unittest2
# Needs Arraymancer: nim c -r -d:features.nimdrake.tensor tests/test_tensor.nim
when defined(features.nimdrake.tensor):
  import arraymancer
  import ../src/[ffi, database, qresult, query, types, table_scan, fetch]
  import ../src/compatibility/tensor_table

  suite "Tensor table registration":
    test "registerTensor 2D int32 tensor is queryable":
      let conn = newDatabase().connect()
      let t = [[1'i32, 2, 3], [4, 5, 6]].toTensor()
      conn.registerTensor("t1", t, @["a", "b", "c"])
      let r = conn.execute("SELECT a, b, c FROM t1 ORDER BY a")
      var rows = 0
      for chunk in r:
        check chunk.columnCount == 3
        check chunk.bindAs(0, DuckType.Integer).toSeq == @[1'i32, 4]
        check chunk.bindAs(1, DuckType.Integer).toSeq == @[2'i32, 5]
        check chunk.bindAs(2, DuckType.Integer).toSeq == @[3'i32, 6]
        rows += chunk.len
      check rows == 2

    test "registerTensor 2D float64 tensor with default column names":
      let conn = newDatabase().connect()
      let t = [[1.5'f64, 2.5], [3.5, 4.5]].toTensor()
      conn.registerTensor("t2", t)
      let r = conn.execute("SELECT col_0, col_1 FROM t2 ORDER BY col_0")
      var rows = 0
      for chunk in r:
        check chunk.bindAs(0, DuckType.Double).toSeq == @[1.5'f64, 3.5]
        check chunk.bindAs(1, DuckType.Double).toSeq == @[2.5'f64, 4.5]
        rows += chunk.len
      check rows == 2
    test "slices, transposed tensors and more than one chunk of rows":
      let conn = newDatabase().connect()
      let big = arange(0'i64, 15_000'i64).reshape(5_000, 3)
      conn.registerTensor("whole", big)
      conn.registerTensor("part", big[1000 .. 3999, 1 .. 2])
      conn.registerTensor("flipped", big.transpose())
      check conn.value(int64, "SELECT sum(col_0 + col_1 + col_2)::BIGINT FROM whole") == 112_492_500
      check conn.value(int64, "SELECT count(*) FROM part") == 3000
      check conn.value(int64, "SELECT min(col_0) FROM part") == 3001
      check conn.value(int64, "SELECT max(col_1) FROM part") == 11_999
      check conn.value(int64, "SELECT count(*) FROM flipped") == 3
      check conn.value(int64, "SELECT max(col_4999) FROM flipped") == 14_999

else:
  suite "Tensor table registration (disabled)":
    test "registerTensor requires -d:features.nimdrake.tensor":
      check true
