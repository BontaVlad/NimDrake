import nimib, nimibook
import ../cookbook_theme
import nimdrake

nbInit(theme = useCookbook)

nbText: """
# Transactions

A transaction groups several statements into one unit: either all of them
commit, or none do. Use `con.transaction:` to commit when the block ends and
roll back if anything raises. Use `con.transient:` when you always want the
block rolled back.

## Commit on success

`con.transaction:` runs `BEGIN`, runs your statements, and runs `COMMIT` at
the end of the block.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  con.execute("CREATE TABLE account (id INTEGER, balance INTEGER)")
  con.execute("INSERT INTO account VALUES (1, 1000), (2, 500)")

  con.transaction:
    con.execute("UPDATE account SET balance = balance - 100 WHERE id = 1")
    con.execute("UPDATE account SET balance = balance + 100 WHERE id = 2")

  echo con.execute("SELECT * FROM account ORDER BY id")

nbText: """
## Roll back on an exception

If anything raises inside the block, `con.transaction:` rolls back every
change and re-raises the exception. Catch it outside the block if you want
to continue.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  con.execute("CREATE TABLE item (id INTEGER, name VARCHAR)")
  con.execute("INSERT INTO item VALUES (1, 'existing')")

  try:
    con.transaction:
      con.execute("INSERT INTO item VALUES (2, 'new')")
      raise newException(ValueError, "abort the batch")
  except ValueError as e:
    echo "rolled back: ", e.msg

  echo con.execute("SELECT count(*)::BIGINT AS n FROM item")

nbText: """
## Read your own changes inside the block

Statements in the same transaction see the changes made before them, so you
can check intermediate state before the block ends.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  con.execute("CREATE TABLE counter (val INTEGER)")
  con.execute("INSERT INTO counter VALUES (0)")

  con.transaction:
    con.execute("UPDATE counter SET val = val + 10")
    echo "inside: ",
      con.execute("SELECT val FROM counter").scalar(DuckType.Integer)

  echo "after commit: ",
    con.execute("SELECT val FROM counter").scalar(DuckType.Integer)

nbText: """
## Always roll back with `transient`

`con.transient:` runs a block inside a transaction that is always rolled
back, even when the block succeeds. Use it for dry runs, try-out queries, and
test setup that should not persist.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  con.execute("CREATE TABLE scratch (v INTEGER)")

  con.transient:
    con.execute("INSERT INTO scratch VALUES (1), (2), (3)")
    echo "inside: ",
      con.execute("SELECT count(*)::BIGINT FROM scratch").scalar(DuckType.BigInt)

  echo "after rollback: ",
    con.execute("SELECT count(*)::BIGINT FROM scratch").scalar(DuckType.BigInt)

nbText: """
## Do not nest transactions

Both templates run plain `BEGIN` and `COMMIT` statements, and DuckDB does not
allow a transaction inside another transaction. A nested block raises
`OperationError`; because the exception leaves the outer block, the outer
transaction rolls back too. Neither template returns a value.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  con.execute("CREATE TABLE note (id INTEGER)")

  try:
    con.transaction:
      con.execute("INSERT INTO note VALUES (1)")
      con.transaction:
        con.execute("INSERT INTO note VALUES (2)")
  except OperationError as e:
    echo "nested transaction rejected: ", e.msg

  echo "rows after rollback: ",
    con.execute("SELECT count(*)::BIGINT FROM note").scalar(DuckType.BigInt)

nbText: """
DuckDB DDL is transactional as well. For an example that creates a type and a
table in one transaction, see [Tables from Nim Types](schema_creation.html).
"""

nbSave
