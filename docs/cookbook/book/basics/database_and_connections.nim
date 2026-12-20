import nimib, nimibook
import ../cookbook_theme
import nimdrake
import std/[os, tables]

nbInit(theme = useCookbook)

nbText: """
# Databases and Connections

A `Database` is the data itself: in memory or in a file. A `Connection` is
your session for running queries. Open one `Database`, then `connect` one or
more connections from it.

## Use an in-memory database

The default database lives in memory. It needs no file and is gone when the
program ends.
"""

nbCodeInBlock:
  let db = newDatabase()
  let con = db.connect()

  echo con.execute("SELECT 42 AS answer")

nbText: """
## Open a file database

Pass a file path to `newDatabase` to open an existing database or create a
new one. Data written to the file survives reopening.
"""

nbCodeInBlock:
  let path = getTempDir() / "cookbook_app.duckdb"
  if fileExists(path):
    removeFile(path)

  block:
    let con = newDatabase(path).connect()
    con.execute("CREATE TABLE setting (key VARCHAR, value VARCHAR)")
    con.execute("INSERT INTO setting VALUES ('theme', 'dark')")

  # Reopen the same file: the row is still there.
  block:
    let con = newDatabase(path).connect()
    echo con.execute("SELECT * FROM setting")

  removeFile(path)

nbText: """
## Set one startup option

`newConfig` builds a `Config` from a table of option names and values. Pass
it to `newDatabase` to apply the options when the database opens.
"""

nbCodeInBlock:
  let config = newConfig({"threads": "2"}.toTable)
  let con = newDatabase(config).connect()

  echo con.execute("SELECT current_setting('threads') AS threads")

nbText: """
## Set several startup options

Add more entries to the same table. You can read any setting back from SQL
with `current_setting`.
"""

nbCodeInBlock:
  let config = newConfig({
    "threads": "2",
    "default_order": "DESC",
  }.toTable)
  let con = newDatabase(config).connect()

  echo con.execute("""
    SELECT
      current_setting('threads') AS threads,
      current_setting('default_order') AS default_order
  """)

nbText: """
## Change a setting at runtime

Run `SET` to change a setting after the database is open, and read it back
with `current_setting`.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  con.execute("SET threads = 3")
  echo con.execute("SELECT current_setting('threads') AS threads")

nbText: """
## Invalid settings raise `OperationError`

Unknown option names raise `OperationError` when the database opens. Invalid
values, such as `threads` set to `"many"`, raise earlier, in `newConfig`.
"""

nbCodeInBlock:
  try:
    discard newDatabase(newConfig({
      "threads": "2",
      "bogus_option": "1",
    }.toTable))
  except OperationError as e:
    echo "invalid setting: ", e.msg

nbText: """
## Open a database read-only

Reopen an existing file with `access_mode` set to `read_only` to block
writes. Reads work as usual; a write raises `OperationError`.
"""

nbCodeInBlock:
  let path = getTempDir() / "cookbook_readonly.duckdb"
  if fileExists(path):
    removeFile(path)

  block:
    let con = newDatabase(path).connect()
    con.execute("CREATE TABLE item (x INTEGER)")
    con.execute("INSERT INTO item VALUES (1), (2)")

  let config = newConfig({"access_mode": "read_only"}.toTable)
  let con = newDatabase(path, config).connect()

  echo con.execute("SELECT x FROM item ORDER BY x")
  try:
    con.execute("INSERT INTO item VALUES (3)")
  except OperationError as e:
    echo "write rejected: ", e.msg

  removeFile(path)

nbText: """
## Share data between connections

Connections opened from one `Database` see the same data. Changes committed
on one connection are visible to the others.
"""

nbCodeInBlock:
  let db = newDatabase()
  let con1 = db.connect()
  let con2 = db.connect()

  con1.execute("CREATE TABLE t (i INTEGER)")
  con1.execute("INSERT INTO t VALUES (1)")
  echo con2.execute("SELECT * FROM t")

nbText: """
For threads, concurrent writes, and write conflicts, see
[Threads and Concurrency](../advanced/concurrency.html).
"""

nbSave
