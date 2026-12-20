import nimib, nimibook
import ../cookbook_theme
import nimdrake

nbInit(theme = useCookbook)

nbText: """
# Threads and Concurrency

One `Database` can serve many connections, and a process can read and write
from several connections or threads at the same time. This chapter shows the
safe patterns; for the full model, see the
[DuckDB concurrency guide](https://duckdb.org/docs/stable/connect/concurrency).
"""

nbText: """
## Open several connections to one database

Every call to `connect()` on the same `Database` opens another connection to
the same data. A table created on one connection is visible on the others.
"""

nbCodeInBlock:
  let db = newDatabase()
  let con1 = db.connect()
  let con2 = db.connect()

  con1.execute("CREATE TABLE note (id INTEGER, text VARCHAR)")
  con1.execute("INSERT INTO note VALUES (1, 'hello')")

  echo con2.execute("SELECT * FROM note")

nbText: """
## Use one connection per thread

A single connection is thread-safe but serializes queries, so do not share
one between threads. Open the `Database` once, pass it to each thread, and
open a connection inside the thread with `withConnection`, which closes it
when the block ends.
"""

nbCodeInBlock:
  let db = newDatabase()
  let mainConn = db.connect()
  mainConn.execute("""
    CREATE TABLE results (
      thread_id INTEGER,
      a INTEGER,
      b INTEGER,
      total INTEGER
    )
  """)

  proc worker(args: tuple[db: Database, id: int]) {.thread.} =
    args.db.withConnection(conn):
      let a = args.id * 10
      let b = args.id * 20
      conn.execute("INSERT INTO results VALUES (?, ?, ?, ?)",
        (args.id.int32, a.int32, b.int32, (a + b).int32))

  var threads = newSeq[Thread[tuple[db: Database, id: int]]](4)
  for i in 0 ..< 4:
    createThread(threads[i], worker, (db, i))
  joinThreads(threads)

  echo mainConn.execute("SELECT * FROM results ORDER BY thread_id")

nbText: """
On Nim 2.4, NimDrake registers DuckDB's worker threads with Nim's allocator
before entering your callbacks (scalar functions, table functions, scans, and
replacement scans), so callbacks can allocate safely. Your own data shared
between threads still needs synchronization.
"""

nbText: """
## Append from two transactions

Inserts and appends never conflict, even to the same table. Two connections
can each run a transaction that inserts rows, and both transactions commit.
"""

nbCodeInBlock:
  let db = newDatabase()
  let con1 = db.connect()
  let con2 = db.connect()
  con1.execute("CREATE TABLE log (id INTEGER, note VARCHAR)")

  con1.transaction:
    con2.transaction:
      con1.execute("INSERT INTO log VALUES (1, 'from connection 1')")
      con2.execute("INSERT INTO log VALUES (2, 'from connection 2')")

  echo con1.execute("SELECT id, note FROM log ORDER BY id")

nbText: """
## Handle a conflicting update and retry

DuckDB uses optimistic concurrency: a transaction sees its own snapshot and
checks for conflicts when it writes. If two transactions update the same row,
the second write raises `OperationError`. Roll it back and retry after the
first transaction commits.
"""

nbCodeInBlock:
  let db = newDatabase()
  let con1 = db.connect()
  let con2 = db.connect()
  con1.execute("CREATE TABLE ticket (id INTEGER, available INTEGER)")
  con1.execute("INSERT INTO ticket VALUES (1, 5)")

  con1.transaction:
    con2.execute("BEGIN")
    con1.execute("UPDATE ticket SET available = available - 1 WHERE id = 1")

    try:
      con2.execute("UPDATE ticket SET available = available - 1 WHERE id = 1")
      echo "second update: no conflict"
      con2.execute("COMMIT")
    except OperationError:
      echo "second update: conflict"
      con2.execute("ROLLBACK")

  # con1 has committed. Retry on con2; it is back in autocommit mode.
  con2.execute("UPDATE ticket SET available = available - 1 WHERE id = 1")
  echo "remaining tickets: ", con1.execute(
    "SELECT available FROM ticket WHERE id = 1").scalar(DuckType.Integer)

nbText: """
## Read from many processes

Only one process can open a database file in read-write mode. Other processes
that only read can open the same file with `access_mode = read_only`; see
[Databases and Connections](../basics/database_and_connections.html) for the
configuration snippet. Writes from a read-only connection are rejected.

The [DuckDB concurrency guide](https://duckdb.org/docs/stable/connect/concurrency)
covers the full model: MVCC snapshots, optimistic write conflicts, and
multi-process access.
"""

nbSave
