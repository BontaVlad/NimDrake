import unittest2
import std/[sequtils, tables]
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
      let p = con.profile
      check p.hasMetrics
    check not con.hasProfiling
