import unittest2
import std/[os, sequtils, strutils, tables]
import ../src/nimdrake

proc operatorName(node: ProfileNode): string =
  if node.metrics.hasKey("OPERATOR_NAME"):
    node.metrics["OPERATOR_NAME"]
  elif node.metrics.hasKey("name"):
    node.metrics["name"]
  else:
    ""

proc countOperators(node: ProfileNode): int =
  if node.operatorName.len > 0:
    inc result
  for child in node.children:
    result += countOperators(child)

proc hasOperator(node: ProfileNode, name: string): bool =
  if node.operatorName == name:
    return true
  for child in node.children:
    if child.hasOperator(name):
      return true

proc hasMetrics(node: ProfileNode): bool =
  node.metrics.len > 0 or node.children.any(hasMetrics)

proc hasProfiling(con: Connection): bool =
  con.execute(
    "SELECT coalesce(current_setting('enable_profiling'), '')").scalar(
      DuckType.Varchar).len > 0

suite "profiling":
  test "profile of a join has child operator nodes":
    let con = newDatabase().connect()
    con.execute("""
      CREATE TABLE a (x INTEGER);
      INSERT INTO a VALUES (1), (2);
      CREATE TABLE b (x INTEGER);
      INSERT INTO b VALUES (2), (3);
    """)
    var root: ProfileNode
    con.withProfiling:
      con.execute("SELECT a.x FROM a JOIN b ON a.x = b.x;")
      root = con.profile
      # A later query must not invalidate the copied profile.
      con.execute("CREATE TABLE c (y INTEGER);")
    check hasMetrics(root)
    check root.children.len >= 1
    check countOperators(root) >= 1
    check root.hasOperator("HASH_JOIN")
    check not con.hasProfiling
    expect OperationError:
      discard con.profile

  test "no profile available raises OperationError":
    let con = newDatabase().connect()
    expect OperationError:
      discard con.profile

  test "withProfiling restores the earlier setting":
    let con = newDatabase().connect()
    con.execute("PRAGMA enable_profiling='no_output';")
    con.withProfiling:
      con.execute("SELECT 1;")
      let p = con.profile
      check p.hasMetrics
    check con.execute(
      "SELECT current_setting('enable_profiling')").scalar(
        DuckType.Varchar) == "no_output"
    con.execute("PRAGMA disable_profiling;")
    con.withProfiling:
      con.execute("SELECT 2;")
      # Not `p` again: Nim 2.2.6 and older leak a block's declarations into
      # the caller when resolving the withProfiling overloads.
      let p2 = con.profile
      check p2.hasMetrics
    check not con.hasProfiling

  test "withProfiling restores every earlier profiling mode":
    # currentSetting reads the mode through the C API; whatever it returns is
    # what endProfiling restores, so each mode must survive a round trip.
    let con = newDatabase().connect()
    let outPath = getTempDir() / "nimdrake_profiling_restore.txt"
    con.execute("SET profiling_output = '" & outPath & "';")
    for mode in ["json", "query_tree", "query_tree_optimizer", "no_output"]:
      con.execute("PRAGMA enable_profiling='" & mode & "';")
      con.withProfiling:
        con.execute("SELECT 42;")
        check con.profile.hasMetrics
      check con.execute("SELECT current_setting('enable_profiling')").scalar(
        DuckType.Varchar) == mode
    con.execute("PRAGMA disable_profiling;")
    con.withProfiling:
      con.execute("SELECT 43;")
    check not con.hasProfiling
    removeFile(outPath)

proc duckdbMajor(): int =
  ## Major version of the linked DuckDB library ("v2.0.1" -> 2).
  parseInt(($duckdb_library_version()).strip(chars = {'v'}).split('.')[0])

# The profile readers follow DuckDB 2.x's profile layout (and `tracked_metrics`);
# on DuckDB 1.x they are documented to return zeros, so their tests are skipped.
let readersSupported = duckdbMajor() >= 2

template readerTest(name: string, body: untyped) =
  test name:
    if not readersSupported:
      skip()
    else:
      body

suite "profile readers":
  setup:
    let con = newDatabase().connect()
    con.execute("""
      CREATE TABLE a AS SELECT range AS x FROM range(1000);
      CREATE TABLE b AS SELECT range * 2 AS x FROM range(500);
    """)
  const joinSql = "SELECT count(*) FROM a JOIN b ON a.x = b.x WHERE a.x < 600"

  readerTest "operators: name, rows, timing and extra info":
    let root = con.profileQuery(joinSql)
    check root.kind == pnkQuery
    let joins = root.find("HASH_JOIN")
    check joins.len == 1
    check joins[0].kind == pnkOperator
    check joins[0].rows == 300
    check joins[0].timing >= 0.0
    check "Conditions" in joins[0].extraInfo
    check root.find("NO_SUCH_OPERATOR").len == 0
    let scans = root.find("TABLE_SCAN")
    check scans.len == 2
    for scan in scans:
      check scan.operatorType == "TABLE_SCAN"
    check root.operatorType == ""
    var names: seq[string]
    for depth, op in root.operators:
      check op.kind == pnkOperator
      names.add op.name
    check "HASH_JOIN" in names
    check countOperators(root) == names.len

  readerTest "operators depth starts at 0 and grows by at most 1":
    let root = con.profileQuery(joinSql)
    var last = -1
    var first = true
    for depth, op in root.operators:
      if first:
        check depth == 0
        first = false
      check depth <= last + 1
      last = depth

  readerTest "latency, cpuTime and queryMetrics":
    let root = con.profileQuery(joinSql)
    check root.latency > 0.0
    check root.cpuTime > 0.0
    check root.queryMetrics.len > 0

  readerTest "$ renders the query line and one line per operator":
    let root = con.profileQuery(joinSql)
    let lines = ($root).splitLines
    check lines[0].startsWith("QUERY latency=")
    check "cpu=" in lines[0]
    check lines.len == 1 + countOperators(root)
    check lines.anyIt(it.strip.startsWith("HASH_JOIN rows=300 time="))

  readerTest "metric readers fall back to defaults":
    let root = con.profileQuery(joinSql)
    check root.metric("NO_SUCH_METRIC", "x") == "x"
    check root.metricFloat("NO_SUCH_METRIC", 1.5) == 1.5
    check root.metricInt("NO_SUCH_METRIC", 7) == 7

  readerTest "profileQuery restores profiling and metric settings":
    let selection = con.execute(
      "SELECT current_setting('tracked_metrics')::VARCHAR").scalar(
        DuckType.Varchar)
    discard con.profileQuery(joinSql)
    check not con.hasProfiling
    let onlyQuery = con.profileQuery(joinSql, ["query.*"])
    check onlyQuery.latency > 0.0
    check countOperators(onlyQuery) == 0
    check con.execute(
      "SELECT current_setting('tracked_metrics')::VARCHAR").scalar(
        DuckType.Varchar) == selection
    check countOperators(con.profileQuery(joinSql)) > 0

  readerTest "explain returns the plan without running the query":
    let plan = con.explain(joinSql).toLowerAscii.replace("_", " ")
    check "hash join" in plan
    check not con.hasProfiling
