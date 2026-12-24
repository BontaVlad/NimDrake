import std/strutils
import unittest2

when defined(features.nimdrake.arrow):
  import narrow
  import ../../src/[database, query, qresult, types, nested, arrow, table_scan]
  from ../../src/exceptions import nil
  include ../../src/narrow_table_scan

  proc int64s(conn: Connection, sql: string): seq[int64] =
    for chunk in conn.execute(sql):
      result.add chunk.bindAs(0, DuckType.BigInt).toSeq

  proc stringsOf(conn: Connection, sql: string): seq[string] =
    for chunk in conn.execute(sql):
      result.add chunk.bindAs(0, DuckType.Varchar).toSeq

  suite "arrow lazy scan":
    test "int64, NULLs and long strings":
      let schema = newSchema([
        newField[int64]("id"),
        newField[string]("s"),
      ])
      var builder = newRecordBatchBuilder(schema)
      var idCol = columnBuilder[int64](builder, 0)
      var sCol = columnBuilder[string](builder, 1)
      idCol.append(1'i64)
      sCol.append("a string longer than twelve bytes")
      idCol.appendNull()
      sCol.appendNull()
      idCol.append(3'i64)
      sCol.append("short")
      let batch = builder.flush()

      let conn = newDatabase().connect()
      let conn2 = conn
      conn.register(newArrowSource(batch, conn), name = "lazy_basic")
      check conn2.execute("SELECT count(*) FROM lazy_basic").len == 1
      let ids = int64s(conn, "SELECT id FROM lazy_basic ORDER BY id NULLS LAST")
      check ids == @[1'i64, 3'i64, 0'i64]
      var nullCount = 0
      for chunk in conn.execute("SELECT id FROM lazy_basic"):
        let v = chunk.bindAs(0, DuckType.BigInt)
        for i in 0 ..< v.len:
          if not v.valid(i): inc nullCount
      check nullCount == 1
      let ss = stringsOf(conn, "SELECT s FROM lazy_basic WHERE s IS NOT NULL ORDER BY s")
      check ss == @["a string longer than twelve bytes", "short"]

    test "lists":
      let source = newDatabase().connect()
      let stmt = source.newStatement("""
        SELECT [seq, seq + 1] AS xs FROM generate_series(1, 2048) AS t(seq)
      """)
      var batch: RecordBatch
      for candidate in source.executeStreaming(stmt).toArrowStream():
        batch = candidate
        break
      let conn = newDatabase().connect()
      conn.register(newArrowSource(batch, conn), name = "lazy_lists")
      let total = int64s(conn, "SELECT sum(length(xs))::BIGINT FROM lazy_lists")
      check total == @[4096'i64]
      for chunk in conn.execute("SELECT xs FROM lazy_lists LIMIT 2"):
        let lists = toList[DuckType.BigInt](chunk.bindAs(0, DuckType.List))
        check lists == @[@[1'i64, 2], @[2'i64, 3]]

    test "more than 2048 rows":
      const Rows = 4097
      let schema = newSchema([newField[int64]("x")])
      var values = newSeq[int64](Rows)
      for i in 0 ..< Rows: values[i] = i.int64
      let batch = newRecordBatch(schema, newArray[int64](values))
      let conn = newDatabase().connect()
      conn.register(newArrowSource(batch, conn), name = "lazy_big")
      check int64s(conn, "SELECT sum(x)::BIGINT FROM lazy_big") == @[(Rows.int64 * (Rows - 1)) div 2]
      check int64s(conn, "SELECT count(*)::BIGINT FROM lazy_big") == @[Rows.int64]
      var chunks = 0
      for chunk in conn.execute("SELECT x FROM lazy_big"):
        discard chunk
        inc chunks
      check chunks >= 2

    test "multi-batch ArrowTable":
      let schema = newSchema([newField[int64]("x")])
      # Build via chunked arrays: narrow's newArrowTable(schema, @[batches])
      # crashes in arrow::Table::FromRecordBatches.
      let ca = newChunkedArray[int64](@[
        newArray[int64](@[1'i64, 2'i64]),
        newArray[int64](@[3'i64, 4'i64]),
        newArray[int64](@[5'i64, 6'i64, 7'i64]),
      ])
      let table = newArrowTableFromChunkedArrays(schema, [ca.toPtr])
      let conn = newDatabase().connect()
      conn.register(newArrowSource(table, conn), name = "lazy_table")
      check int64s(conn, "SELECT count(*)::BIGINT FROM lazy_table") == @[7'i64]
      check int64s(conn, "SELECT sum(x)::BIGINT FROM lazy_table") == @[28'i64]
      let vals = int64s(conn, "SELECT x FROM lazy_table ORDER BY x")
      check vals == @[1'i64, 2'i64, 3'i64, 4'i64, 5'i64, 6'i64, 7'i64]

    test "empty RecordBatch and empty ArrowTable":
      let schema = newSchema([newField[int64]("x")])
      let emptyBatch = newRecordBatch(schema, newArray[int64](newSeq[int64]()))
      let conn = newDatabase().connect()
      conn.register(newArrowSource(emptyBatch, conn), name = "lazy_empty")
      check conn.execute("SELECT x FROM lazy_empty").len == 0

      let source = newDatabase().connect()
      let stmt = source.newStatement("SELECT 1::BIGINT AS x WHERE false")
      let emptyTable = source.executeStreaming(stmt).toArrowTable()
      conn.register(newArrowSource(emptyTable, conn), name = "lazy_empty_table")
      check conn.execute("SELECT x FROM lazy_empty_table").len == 0

    test "projection converts only requested columns":
      let schema = newSchema([
        newField[int64]("a"),
        newField[string]("b"),
        newField[float64]("c"),
      ])
      var a = newSeq[int64](3000)
      var b = newSeq[string](3000)
      var c = newSeq[float64](3000)
      for i in 0 ..< 3000:
        a[i] = i.int64
        b[i] = "s" & $i & "-padding-over-twelve"
        c[i] = i.float64
      let batch = newRecordBatch(schema,
        newArray[int64](a), newArray[string](b), newArray[float64](c))
      let conn = newDatabase().connect()
      conn.register(newArrowSource(batch, conn), name = "lazy_proj")
      check stringsOf(conn, "SELECT b FROM lazy_proj WHERE a = 7") == @["s7-padding-over-twelve"]
      check int64s(conn, "SELECT c::BIGINT FROM lazy_proj WHERE a = 9") == @[9'i64]
      check stringsOf(conn, "SELECT b FROM lazy_proj WHERE a = 0") == @["s0-padding-over-twelve"]
      var rows = 0
      for chunk in conn.execute("SELECT a, a, b FROM lazy_proj WHERE a < 2 ORDER BY a"):
        let a1 = chunk.bindAs(0, DuckType.BigInt)
        let a2 = chunk.bindAs(1, DuckType.BigInt)
        let b = chunk.bindAs(2, DuckType.Varchar)
        for i in 0 ..< a1.len:
          check a1[i] == a2[i]
          check b[i].startsWith("s" & $a1[i] & "-padding")
          inc rows
      check rows == 2

    test "LIMIT stops a scan early":
      let schema = newSchema([newField[int64]("x")])
      var values = newSeq[int64](10000)
      for i in 0 ..< 10000: values[i] = i.int64
      let batch = newRecordBatch(schema, newArray[int64](values))
      let conn = newDatabase().connect()
      conn.register(newArrowSource(batch, conn), name = "lazy_limit")
      check int64s(conn, "SELECT sum(x)::BIGINT FROM (SELECT x FROM lazy_limit LIMIT 5)") == @[10'i64]

    test "two scans at once in a self-join":
      let schema = newSchema([newField[int64]("x")])
      var values = newSeq[int64](3000)
      for i in 0 ..< 3000: values[i] = i.int64
      let batch = newRecordBatch(schema, newArray[int64](values))
      let conn = newDatabase().connect()
      conn.register(newArrowSource(batch, conn), name = "lazy_join")
      let r = int64s(conn,
        "SELECT count(*)::BIGINT FROM lazy_join a JOIN lazy_join b ON a.x = b.x WHERE a.x < 2500")
      check r == @[2500'i64]

    test "repeated scans and view outliving Nim variable":
      let conn = newDatabase().connect()
      block:
        let schema = newSchema([newField[int64]("x")])
        let batch = newRecordBatch(schema, newArray[int64](@[1'i64, 2'i64, 3'i64]))
        conn.register(newArrowSource(batch, conn), name = "lazy_owned")
      check int64s(conn, "SELECT sum(x)::BIGINT FROM lazy_owned") == @[6'i64]
      check int64s(conn, "SELECT sum(x)::BIGINT FROM lazy_owned") == @[6'i64]

    test "conversion error during scan is OperationError":
      let schema = newSchema([newField[int64]("x"), newField[int64]("y")])
      let batch = newRecordBatch(
        schema, newArray[int64](@[1'i64, 2'i64]), newArray[int64](@[3'i64, 4'i64]))
      let conn = newDatabase().connect()
      let src = newArrowSource(batch, conn)
      duckdb_destroy_arrow_converted_schema(src.conv.handle.addr)
      src.conv.handle = nil
      conn.register(src, name = "lazy_bad")
      expect exceptions.OperationError:
        discard conn.execute("SELECT * FROM lazy_bad")
      # A subset projection builds its own converted schema, so it never uses
      # the broken full-schema handle: only the requested columns convert.
      check int64s(conn, "SELECT y FROM lazy_bad") == @[3'i64, 4'i64]

    test "scan after the registering connection is closed":
      let schema = newSchema([newField[int64]("id"), newField[int64]("b")])
      var builder = newRecordBatchBuilder(schema)
      for i in 0 ..< 5000:
        columnBuilder[int64](builder, 0).append(int64(i))
        columnBuilder[int64](builder, 1).append(int64(i))
      let batch = builder.flush()
      let db = newDatabase()
      block:
        let first = db.connect()
        first.register(newArrowSource(batch, first), name = "outlives")
      let second = db.connect()
      check int64s(second, "SELECT sum(b)::BIGINT FROM outlives") == @[12497500'i64]
      check int64s(second, "SELECT count(*) FROM outlives WHERE id = b") == @[5000'i64]

else:
  echo "Skipping arrow lazy scan tests: arrow feature not enabled"
