## Per-connection prepared-statement cache used by SQL+args overloads.
import std/[options, os, sequtils]
import unittest2
import ../src/nimdrake

type
  Filter = object
    id: int64
    name: string

proc cachedConnection(): Connection =
  result = newDatabase().connect()
  result.statementCacheSize = 32

suite "Statement cache":
  test "on by default":
    let con = newDatabase().connect()
    check con.statementCacheSize == DefaultStatementCacheSize
    check DefaultStatementCacheSize == 32

  test "with the cache off, replaced macros and views are always seen":
    let con = newDatabase().connect()
    con.statementCacheSize = 0
    check con.statementCacheSize == 0
    con.execute("CREATE MACRO plus(x) AS x + 1")
    con.execute("CREATE VIEW v AS SELECT 1::BIGINT AS a")
    check con.value(int64, "SELECT plus(?::BIGINT)", (0'i64,)) == 1
    check con.value(int64, "SELECT a + ?::BIGINT FROM v", (0'i64,)) == 1
    con.execute("CREATE OR REPLACE MACRO plus(x) AS x + 5")
    con.execute("CREATE OR REPLACE VIEW v AS SELECT 5::BIGINT AS a")
    check con.value(int64, "SELECT plus(?::BIGINT)", (0'i64,)) == 5
    check con.value(int64, "SELECT a + ?::BIGINT FROM v", (0'i64,)) == 5

  test "clearStatementCache makes a replaced macro visible":
    let con = cachedConnection()
    con.execute("CREATE MACRO plus(x) AS x + 1")
    check con.value(int64, "SELECT plus(?::BIGINT)", (0'i64,)) == 1
    con.execute("CREATE OR REPLACE MACRO plus(x) AS x + 5")
    con.clearStatementCache()
    check con.value(int64, "SELECT plus(?::BIGINT)", (0'i64,)) == 5

  test "re-registered source and detached database":
    let con = cachedConnection()
    const sql = "SELECT count(*) FROM people WHERE id >= ?"
    con.register(@[Filter(id: 1, name: "a")], name = "people")
    check con.value(int64, sql, (0'i64,)) == 1
    con.register(@[Filter(id: 1, name: "a"), Filter(id: 2, name: "b")],
      name = "people")
    check con.value(int64, sql, (0'i64,)) == 2

    let path = getTempDir() / "nimdrake_stmt_cache_" & $getCurrentProcessId() & ".db"
    removeFile(path)
    con.execute("ATTACH '" & path & "' AS other")
    con.execute("CREATE TABLE other.t AS SELECT 1::BIGINT AS a")
    check con.value(int64, "SELECT a FROM other.t WHERE a = ?", (1'i64,)) == 1
    con.execute("DETACH other")
    block:
      let reopened = newDatabase(path).connect()
      check reopened.value(int64, "SELECT a FROM t WHERE a = ?", (1'i64,)) == 1
    removeFile(path)

  test "repeats with different args and types":
    let con = cachedConnection()
    check con.value(int64, "SELECT ?::BIGINT", (1'i64,)) == 1
    check con.value(int64, "SELECT ?::BIGINT", (2'i64,)) == 2
    check con.value(int32, "SELECT ?::INTEGER", (3'i32,)) == 3
    check con.value(string, "SELECT CAST(? AS VARCHAR)", ("a",)) == "a"
    check con.value(string, "SELECT CAST(? AS VARCHAR)", ("b",)) == "b"
    check con.value(float64, "SELECT ?::DOUBLE", (1.5,)) == 1.5
    check con.value(bool, "SELECT ?::BOOLEAN", (true,)) == true
    check con.value(bool, "SELECT ?::BOOLEAN", (false,)) == false

    con.execute("CREATE TABLE t (id BIGINT, name VARCHAR)")
    con.executeMaterialized("INSERT INTO t VALUES (?, ?)", (1'i64, "ada"))
    con.executeMaterialized("INSERT INTO t VALUES (?, ?)", (2'i64, "linus"))
    check con.value(string, "SELECT name FROM t WHERE id = ?", (1'i64,)) == "ada"
    check con.value(string, "SELECT name FROM t WHERE id = ?", (2'i64,)) == "linus"

    check con.value(string,
      "SELECT name FROM t WHERE id = $id AND name = $name",
      Filter(id: 2, name: "linus")) == "linus"

  test "fetch helpers use cached statements with arguments":
    type User = object
      id: int64
      name: string
    let con = cachedConnection()
    con.execute("CREATE TABLE u (id BIGINT, name VARCHAR)")
    con.executeMaterialized("INSERT INTO u VALUES (?, ?)", (1'i64, "ada"))
    con.executeMaterialized("INSERT INTO u VALUES (?, ?)", (2'i64, "linus"))
    const SQL = "SELECT id, name FROM u WHERE id > ? ORDER BY id"
    check con.all(User, SQL, (0'i64,)).len == 2
    check con.all(User, SQL, (1'i64,)).mapIt(it.name) == @["linus"]
    let oneUser = con.one(User, "SELECT id, name FROM u WHERE id = ?", (2'i64,))
    check oneUser.get().name == "linus"
    check con.value(int64, "SELECT count(*) FROM u WHERE id > ?", (0'i64,)) == 2
    var names: seq[string]
    for row in con.stream(User, SQL, (0'i64,)):
      names.add row.name
    check names == @["ada", "linus"]
    names.setLen(0)
    for row in con.stream(User, SQL, (1'i64,)):
      names.add row.name
    check names == @["linus"]

  test "nested use while iterating a streaming result of the same SQL":
    const SQL = "SELECT ?::BIGINT AS x"
    let con = cachedConnection()
    let outer = con.executeStreaming(SQL, (10'i64,))
    var nestedFailed = false
    var streamFailed = false
    var got = -1'i64
    try:
      var first = true
      for chunk in outer:
        if first:
          first = false
          try:
            check con.value(int64, SQL, (20'i64,)) == 20
          except OperationError:
            nestedFailed = true
        got = chunk.vector(0).bindAs(DuckType.BigInt)[0]
    except OperationError:
      streamFailed = true
    check got == 10
    if nestedFailed:
      # DuckDB 2.x refuses the nested query and leaves the outer stream intact.
      check not streamFailed
    else:
      # DuckDB 1.x ran the nested query and closed the outer stream.
      check streamFailed
    # The connection and cache remain usable afterwards.
    check con.value(int64, SQL, (30'i64,)) == 30

  test "ALTER and DROP+CREATE between uses":
    let con = cachedConnection()
    con.execute("CREATE TABLE schema_t (id BIGINT, name VARCHAR)")
    con.execute("INSERT INTO schema_t VALUES (1, 'a')")
    const SQL = "SELECT id FROM schema_t WHERE id = ?"
    const NameSQL = "SELECT name FROM schema_t WHERE id = ?"
    check con.value(int64, SQL, (1'i64,)) == 1
    check con.value(string, NameSQL, (1'i64,)) == "a"
    con.execute("ALTER TABLE schema_t ADD COLUMN extra VARCHAR")
    check con.value(int64, SQL, (1'i64,)) == 1
    check con.value(string, NameSQL, (1'i64,)) == "a"
    con.execute("DROP TABLE schema_t")
    con.execute("CREATE TABLE schema_t (id BIGINT, label VARCHAR)")
    con.execute("INSERT INTO schema_t VALUES (2, 'b')")
    check con.value(int64, SQL, (2'i64,)) == 2
    # A stale query whose column disappeared errors and drops its entry.
    expect(OperationError):
      discard con.value(string, NameSQL, (2'i64,))
    con.execute("DROP TABLE schema_t")
    con.execute("CREATE TABLE schema_t (id BIGINT, name VARCHAR)")
    con.execute("INSERT INTO schema_t VALUES (3, 'c')")
    check con.value(string, NameSQL, (3'i64,)) == "c"

  test "execution error drops the entry and the next call succeeds":
    let con = cachedConnection()
    con.execute("CREATE TABLE err_t (id BIGINT PRIMARY KEY)")
    con.executeMaterialized("INSERT INTO err_t VALUES (?)", (1'i64,))
    expect(OperationError):
      con.executeMaterialized("INSERT INTO err_t VALUES (?)", (1'i64,))
    con.executeMaterialized("INSERT INTO err_t VALUES (?)", (2'i64,))
    check con.value(int64, "SELECT count(*) FROM err_t WHERE id > ?", (0'i64,)) == 2
    expect(ValueError):
      discard con.executeMaterialized("INSERT INTO err_t VALUES (?)",
        (1'i64, 2'i64))
    con.executeMaterialized("INSERT INTO err_t VALUES (?)", (3'i64,))
    check con.value(int64, "SELECT count(*) FROM err_t") == 3

  test "eviction and shrinking":
    let con = cachedConnection()
    check con.statementCacheSize == 32
    con.statementCacheSize = 2
    check con.statementCacheSize == 2
    for i in 0 ..< 5:
      check con.value(int64, "SELECT ?::BIGINT + " & $i, (1'i64,)) == 1 + i
    check con.value(int64, "SELECT ?::BIGINT + 0", (4'i64,)) == 4
    con.statementCacheSize = 1
    check con.statementCacheSize == 1
    check con.value(int64, "SELECT ?::BIGINT + 1", (4'i64,)) == 5
    con.statementCacheSize = 0
    check con.value(int64, "SELECT ?::BIGINT + 2", (4'i64,)) == 6
    expect(ValueError):
      con.statementCacheSize = -1

  test "size 0 disables caching":
    let con = cachedConnection()
    con.statementCacheSize = 0
    check con.statementCacheSize == 0
    con.execute("CREATE TABLE zero_t (x BIGINT)")
    con.executeMaterialized("INSERT INTO zero_t VALUES (?)", (1'i64,))
    con.executeMaterialized("INSERT INTO zero_t VALUES (?)", (2'i64,))
    check con.value(int64, "SELECT count(*) FROM zero_t WHERE x > ?", (0'i64,)) == 2
    con.clearStatementCache()

  test "use inside a transaction and after rollback":
    let con = cachedConnection()
    con.execute("CREATE TABLE tx_t (id BIGINT)")
    con.transaction:
      con.executeMaterialized("INSERT INTO tx_t VALUES (?)", (1'i64,))
      check con.value(int64, "SELECT count(*) FROM tx_t WHERE id = ?",
        (1'i64,)) == 1
    check con.value(int64, "SELECT count(*) FROM tx_t WHERE id = ?",
      (1'i64,)) == 1
    con.execute("BEGIN TRANSACTION")
    con.executeMaterialized("INSERT INTO tx_t VALUES (?)", (2'i64,))
    check con.value(int64, "SELECT count(*) FROM tx_t WHERE id = ?",
      (2'i64,)) == 1
    con.execute("ROLLBACK")
    check con.value(int64, "SELECT count(*) FROM tx_t WHERE id = ?",
      (2'i64,)) == 0
    check con.value(int64, "SELECT count(*) FROM tx_t WHERE id = ?",
      (1'i64,)) == 1

  test "statements are destroyed when the connection closes":
    block:
      let con = cachedConnection()
      con.execute("CREATE TABLE close_t (id BIGINT, name VARCHAR)")
      for i in 1 .. 10:
        con.executeMaterialized("INSERT INTO close_t VALUES (?, ?)",
          (i.int64, "n" & $i))
      check con.value(int64, "SELECT count(*) FROM close_t WHERE id > ?",
        (5'i64,)) == 5
      con.clearStatementCache()
      check con.value(string, "SELECT name FROM close_t WHERE id = ?",
        (7'i64,)) == "n7"
      con.statementCacheSize = 2
      for i in 1 .. 4:
        check con.value(int64, "SELECT count(*) FROM close_t WHERE id > ?",
          (i.int64,)) == 10 - i
    # ASan/LSan validation catches leaked cached statements at exit.

  test "statementCacheStats counts hits, misses and evictions":
    let con = newDatabase().connect()
    con.execute("CREATE TABLE stats_t (id BIGINT)")
    con.execute("INSERT INTO stats_t SELECT range FROM range(10)")
    con.resetStatementCacheStats()
    const q1 = "SELECT count(*) FROM stats_t WHERE id > ?"
    const q2 = "SELECT count(*) FROM stats_t WHERE id < ?"
    for i in 0 ..< 3:
      check con.value(int64, q1, (i.int64,)) == 9 - i
    var s = con.statementCacheStats
    check s.misses == 1
    check s.hits == 2
    check s.evictions == 0
    check s.size == 1
    check s.capacity == DefaultStatementCacheSize
    con.statementCacheSize = 1
    check con.value(int64, q2, (5'i64,)) == 5   # miss, evicts q1
    check con.value(int64, q1, (5'i64,)) == 4   # miss again, evicts q2
    s = con.statementCacheStats
    check s.misses == 3
    check s.hits == 2
    check s.evictions == 2
    check s.size == 1
    check s.capacity == 1
    con.resetStatementCacheStats()
    s = con.statementCacheStats
    check s.hits == 0 and s.misses == 0 and s.evictions == 0
    check s.size == 1

  test "statementCacheStats counts nothing while the cache is off":
    let con = newDatabase().connect()
    con.statementCacheSize = 0
    for i in 0 ..< 3:
      check con.value(int64, "SELECT ?::BIGINT + 1", (i.int64,)) == i + 1
    let s = con.statementCacheStats
    check s.hits == 0 and s.misses == 0 and s.size == 0 and s.capacity == 0
