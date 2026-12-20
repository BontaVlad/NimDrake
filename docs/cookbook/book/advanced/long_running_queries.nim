import nimib, nimibook
import ../cookbook_theme
import nimdrake
import std/tables

nbInit(theme = useCookbook)

nbText: """
# Long-Running Queries

A normal `execute` call blocks until the query finishes. A pending result lets
you drive execution yourself with `step()`, so you can keep a UI responsive,
report progress, or cancel a query with `interrupt()`.
"""

nbText: """
## Step through a query

Prepare a statement, create a pending streaming result with
`newPendingStreamingResult`, and call `step()` until `isFinished` is true.
Then read the rows with `executeStreaming(pending)`.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  let stmt = con.newStatement("SELECT i FROM range(100000) t(i)")

  var pending = newPendingStreamingResult(stmt)
  var state = PendingState.NotReady
  var steps = 0
  while true:
    state = pending.step()
    if state.isFinished:
      break
    inc steps
    if steps >= 1_000_000: break  # hang guard

  echo "final state: ", state
  if state == PendingState.Error:
    echo "query failed: ", pending.error
  else:
    let res = pending.executeStreaming()
    var rows, total = 0'i64
    for chunk in res:
      for value in chunk.bindAs(0, DuckType.BigInt):
        inc rows
        total += value
    echo "rows: ", rows, ", sum: ", total

nbText: """
## Watch query progress

`con.queryProgress` reports the progress of the query currently running on
that connection. `percentage` is `0` to `100` while a query runs and `-1` when
the connection is idle. The exact value and how often it changes depend on
timing and machine speed, so treat it as a hint rather than a fixed number.
"""

nbCodeInBlock:
  let cfg = newConfig({"threads": "1"}.toTable)
  let con = newDatabase(cfg).connect()
  con.execute("""
    CREATE TABLE tbl AS
    SELECT range AS a, range % 10 AS b FROM range(10000)
  """)
  con.execute("CREATE TABLE tbl_2 AS SELECT range AS a FROM range(10000)")
  con.execute("SET enable_progress_bar = true")
  con.execute("SET enable_progress_bar_print = false")

  echo "idle percentage: ", con.queryProgress.percentage

  let stmt = con.newStatement(
    "SELECT count(*) AS n FROM tbl WHERE a = (SELECT min(a) FROM tbl_2)")
  var pending = newPendingStreamingResult(stmt)

  var sawProgress = false
  var steps = 0
  while true:
    let state = pending.step()
    let pct = con.queryProgress.percentage
    if pct >= 0.0 and pct <= 100.0:
      sawProgress = true
    if state.isFinished:
      break
    inc steps
    if steps >= 1_000_000: break  # hang guard
  echo "progress reported while running: ", sawProgress

  type CountRow = object
    n: int64
  let res = pending.executeStreaming()
  for row in res.rows(CountRow):
    echo "result: ", row.n

nbText: """
## Cancel a query with interrupt

`con.interrupt()` asks the connection to stop its current query. You can call
it from another thread while a query runs, or between `step()` calls. The
pending result then finishes in `PendingState.Error`; `pending.error` has the
message.
"""

nbCodeInBlock:
  let cfg = newConfig({"threads": "1"}.toTable)
  let con = newDatabase(cfg).connect()
  con.execute("CREATE TABLE big AS SELECT range AS a FROM range(2000000)")

  let stmt = con.newStatement("SELECT sum(sin(a::DOUBLE)) AS s FROM big")
  var pending = newPendingStreamingResult(stmt)
  discard pending.step()
  con.interrupt()

  var state = PendingState.NotReady
  var guard = 0
  while true:
    state = pending.step()
    if state.isFinished or state == PendingState.Error:
      break
    inc guard
    if guard >= 1_000_000: break  # hang guard

  echo "state after interrupt: ", state
  if state == PendingState.Error:
    echo "error: ", pending.error

nbText: """
## Pending states

| State | Meaning |
| --- | --- |
| `Ready` | The query is done and the result is ready. Read it with `executeStreaming(pending)`. |
| `NotReady` | No result yet; call `step()` again. |
| `NoTasksAvailable` | No task ran in that call; call `step()` again. |
| `Error` | The query failed; read `pending.error`. |

`isFinished` is true for `Ready` and `Error`. On `Error`, do not call
`executeStreaming(pending)`. Use `newPendingStreamingResult` whenever you
want to read rows from a pending result.
"""

nbSave
