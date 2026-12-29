## Opt-in time split between DuckDB and NimDrake, per thread.
##
## Build with `-d:nimdrakeStats` to count, on the calling thread, how long
## queries spend in each phase:
##
## - `prepare`: DuckDB parsing and planning a statement (`newStatement`,
##   including statements prepared for the statement cache);
## - `execute`: DuckDB running a query (`execute`, `executeMaterialized`,
##   `executeStreaming`); for a materialized result this is the whole query;
## - `fetch`: handing result chunks to NimDrake (`duckdb_fetch_chunk`); for a
##   streaming result this is where DuckDB computes each chunk;
## - `decode`: NimDrake turning chunks into Nim values in typed fetch (`all`,
##   `one`, `toSeq`, `toSeqInto`, `rows(T)`, `stream(T)`, the `query` DSL).
##
## Time spent in your own code, and reads through `bindAs`/`[]`, is not
## counted. Without the define every hook compiles to nothing and
## `fetchStats` returns zeros.
##
## .. code-block:: nim
##   resetFetchStats()
##   let rows = con.all(Customer, "SELECT * FROM customer")
##   echo fetchStats()   # prepare/execute/fetch/decode times and counts
import std/[monotimes, strutils, times]

type
  FetchStats* = object ## Counters of `-d:nimdrakeStats` (see the module docs).
    prepares*: int        ## Statements prepared.
    executes*: int        ## Queries executed.
    chunks*: int          ## Result chunks fetched.
    rowsFetched*: int     ## Rows in the fetched chunks.
    rowsDecoded*: int     ## Rows decoded by typed fetch.
    prepareTime*: Duration
    executeTime*: Duration
    fetchTime*: Duration
    decodeTime*: Duration

const statsEnabled* = defined(nimdrakeStats)
  ## Whether this build collects `FetchStats`.

var threadStats {.threadvar.}: FetchStats

proc fetchStats*(): FetchStats =
  ## The counters of the calling thread since it started or since
  ## `resetFetchStats`; all zero unless built with `-d:nimdrakeStats`.
  threadStats

proc resetFetchStats*() =
  ## Sets the calling thread's counters to zero.
  threadStats = FetchStats()

proc ms(d: Duration): string =
  formatFloat(d.inNanoseconds.float / 1e6, ffDecimal, 3) & " ms"

proc `$`*(s: FetchStats): string =
  ## One line per phase, with counts:
  ## `prepare 0.120 ms (1)`, `execute 4.010 ms (1)`, ...
  when not statsEnabled:
    result = "FetchStats: build with -d:nimdrakeStats to collect\n"
  result.add "prepare " & ms(s.prepareTime) & " (" & $s.prepares & " statements)\n"
  result.add "execute " & ms(s.executeTime) & " (" & $s.executes & " queries)\n"
  result.add "fetch   " & ms(s.fetchTime) & " (" & $s.chunks & " chunks, " &
    $s.rowsFetched & " rows)\n"
  result.add "decode  " & ms(s.decodeTime) & " (" & $s.rowsDecoded & " rows)"

proc addStatsTime*(phase: string, d: Duration) =
  ## Internal hook used by `statsTimed`.
  case phase
  of "prepare":
    threadStats.prepareTime += d
    inc threadStats.prepares
  of "execute":
    threadStats.executeTime += d
    inc threadStats.executes
  of "fetch": threadStats.fetchTime += d
  of "decode": threadStats.decodeTime += d
  else: discard

proc statsAdd*(field: string, n: int) =
  ## Internal hook used by `statsCount`.
  case field
  of "chunks": threadStats.chunks += n
  of "rowsFetched": threadStats.rowsFetched += n
  of "rowsDecoded": threadStats.rowsDecoded += n
  else: discard

template statsTimed*(phase: untyped, body: untyped) =
  ## Internal hook: runs `body`, adding its time to `phase` (`prepare`,
  ## `execute`, `fetch` or `decode`) when stats are enabled.
  when statsEnabled:
    let statsStart = getMonoTime()
    try:
      body
    finally:
      addStatsTime(astToStr(phase), getMonoTime() - statsStart)
  else:
    body

template statsCount*(field: untyped, n: int) =
  ## Internal hook: adds `n` to counter `field` (`chunks`, `rowsFetched`,
  ## `rowsDecoded`) when stats are enabled.
  when statsEnabled:
    statsAdd(astToStr(field), n)

template statsTimedValue*(phase, expr: untyped): untyped =
  ## Internal hook: evaluates `expr`, adding its time to `phase` when stats
  ## are enabled, and returns its value.
  when statsEnabled:
    let statsStart = getMonoTime()
    let statsValue = expr
    addStatsTime(astToStr(phase), getMonoTime() - statsStart)
    statsValue
  else:
    expr
