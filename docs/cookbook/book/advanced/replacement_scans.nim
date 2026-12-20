import nimib, nimibook
import ../cookbook_theme
import nimdrake
import std/[os, strutils]

nbInit(theme = useCookbook)

nbText: """
# Replacement Scans

Replacement scans catch table names that DuckDB cannot find in the catalog and
rewrite them into calls to a table function. You register a scan on the
`Database` before running queries; from then on, every unresolved table name
is passed to your callback.
"""

nbText: """
## Map a numeric table name to range

Use `registerReplacementScan(db, proc)` to register a plain proc. When DuckDB
cannot resolve a table name it calls your proc with the name; call
`info.setFunctionName` and add parameters to rewrite it into a table-function
call. Here the quoted table name `"4"` becomes `range(4)`.
"""

nbCodeInBlock:
  proc scan(info: ReplacementScanInfo, tableName: string) =
    try:
      let n = parseInt(tableName)
      info.setFunctionName("range")
      info.addParameter(n.int64)
    except ValueError:
      discard  # not a number: let DuckDB handle the name normally

  let db = newDatabase()
  registerReplacementScan(db, scan)
  let con = db.connect()

  echo con.execute("""SELECT range FROM "4" ORDER BY range""")

nbText: """
Quote a purely numeric name, as in `"4"`, because bare `4` is a number
literal. Parameters are added in order with `addParameter`, which accepts
integers, floats, booleans, strings, blobs, and `NimValue`.
"""

nbText: """
## Map a name to a CSV file

A replacement scan can point any name at any table function. This scan maps
the bare name `events` to `read_csv` with a file path.
"""

nbCode:
  let csvPath = getTempDir() / "nimdrake_events.csv"
  writeFile(csvPath, "id,kind\n1,click\n2,view\n")

  proc eventsScan(info: ReplacementScanInfo, tableName: string) =
    if tableName == "events":
      info.setFunctionName("read_csv")
      info.addParameter(csvPath)

nbCodeInBlock:
  let db = newDatabase()
  registerReplacementScan(db, eventsScan)
  let con = db.connect()

  echo con.execute("""
    SELECT kind, count(*) AS n
    FROM events
    GROUP BY kind
    ORDER BY kind
  """)
  removeFile(csvPath)

nbText: """
The callback lives at module scope because it reads the module-level
`csvPath`. The next recipe shows how to pass settings without a global.
"""

nbText: """
## Pass settings to a scan

The three-argument form `registerReplacementScan(db, proc, data)` passes a
settings object to the proc's third parameter. The object must be a `ref
object` type inheriting `RootObj`. Treat it as read-only: DuckDB may call the
scan from worker threads.
"""

nbCodeInBlock:
  type ScanConfig = ref object of RootObj
    prefix: string

  proc prefixedScan(info: ReplacementScanInfo, tableName: string,
                    cfg: ScanConfig) =
    if tableName.startsWith(cfg.prefix):
      try:
        let n = parseInt(tableName[cfg.prefix.len .. ^1])
        info.setFunctionName("range")
        info.addParameter(n.int64)
      except ValueError:
        discard

  let db = newDatabase()
  registerReplacementScan(db, prefixedScan, ScanConfig(prefix: "num_"))
  let con = db.connect()

  echo con.execute("""SELECT range FROM num_5 ORDER BY range""")

nbText: """
## Let a scan fall through

If your proc returns without calling `setFunctionName`, DuckDB tries the next
registered scan and finally the normal catalog lookup. Real tables keep
working, and unknown names still fail.
"""

nbCodeInBlock:
  proc numericScan(info: ReplacementScanInfo, tableName: string) =
    try:
      let n = parseInt(tableName)
      if n > 0:
        info.setFunctionName("range")
        info.addParameter(n.int64)
    except ValueError:
      discard

  let db = newDatabase()
  registerReplacementScan(db, numericScan)
  let con = db.connect()

  con.execute("CREATE TABLE items (id INTEGER)")
  con.execute("INSERT INTO items VALUES (1), (2)")

  echo "real table rows: ",
    con.execute("SELECT count(*) AS n FROM items").scalar(DuckType.BigInt)
  echo con.execute("""SELECT range FROM "3" ORDER BY range""")

  try:
    discard con.execute("SELECT * FROM missing_table")
    echo "unknown table accepted"
  except OperationError:
    echo "unknown table: OperationError"

nbText: """
## Know where scans apply

Replacement scans are stored on the `Database`, not on a connection, so they
apply to every connection made from that database. Scans run in registration
order until one calls `setFunctionName`. DuckDB may call a scan on a worker
thread while planning a query, so keep the callback thread-safe; NimDrake
registers the thread with Nim's allocator on Nim 2.4. The proc passed to
`registerReplacementScan` must return `void`, take
`(info: ReplacementScanInfo, tableName: string)` (optionally plus `data:
pointer` or a `ref object of RootObj` type), and must not be generic.
"""

nbSave
