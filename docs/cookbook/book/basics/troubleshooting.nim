import nimib, nimibook
import ../cookbook_theme
import nimdrake

nbInit(theme = useCookbook)

nbText: """
# Errors and Troubleshooting

Error messages tell you where a failure came from: DuckDB, NimDrake's type
checks, or the native library. Keep the original message; DuckDB often
includes the SQL location and the binder detail you need.

## Error types

| Error | Typical cause | First action |
| --- | --- | --- |
| `OperationError` | DuckDB rejected an operation | Read the full message |
| `ValueError` | A Nim type or result shape does not match | Inspect result metadata |
| `KeyError` | A named result column does not exist | Inspect `result.columns` |
| Linker error | `libduckdb` was not found at build time | Check library paths |
| Loader error | The native library was not found at run time | Check the binary's rpath |

Catch an error only where you can add context, retry, or take a different
action. Do not replace the native message with a generic one.

## Read DuckDB's error message

`OperationError` covers parser, binder, catalog, conversion, transaction,
and appender failures.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  try:
    con.execute("SELECT missing_column FROM missing_table")
  except OperationError as e:
    echo "query failed: ", e.msg

nbText: """
Add operation context before you propagate the error, but do not log bound
secrets or complete user records. Parser errors point at bad SQL syntax;
binder errors point at missing names or incompatible types; catalog errors
point at missing database objects.

## Fix a vector type mismatch

`bindAs` checks the requested `DuckType` against the result metadata. It
does not convert the column.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  let result = con.execute("SELECT 42::INTEGER AS answer")

  echo "actual kind: ", result.columnKind(0)
  for chunk in result:
    try:
      discard chunk.bindAs(0, DuckType.BigInt)
    except ValueError as e:
      echo e.msg

nbText: """
Change the SQL cast or the `DuckType` in `bindAs`. Do not cast the returned
pointer to a different Nim integer type. Use explicit SQL casts at stable
application boundaries, because DuckDB can infer a wider type after an
expression or aggregate changes.

## Fix an object mapping failure

Object mapping matches column names without regard to letter case. A required
field must exist and hold a non-NULL value; use `Option[T]` for columns that
can be NULL or absent. Do not use an optional field to hide a spelling error
in a required query column. Print `result.columns` before decoding when a
generated query changes its projection.

## Fix native library errors

A build-time message such as `cannot find -lduckdb` means the linker did not
find the native library. Run `just fetch-lib` in a source checkout, or install
DuckDB where `pkg-config` can find it (see [Installation](installation.html)).

A run-time message about a missing shared library means linking succeeded but
the operating-system loader cannot open the library. Inspect the binary's
rpath and the package `src/include` directory.

An `undefined symbol` message usually means the library is older than the
checked-in bindings. Replace the header and library as one matched pair.

## Fix an active streaming query

A streaming result keeps query execution active until iteration finishes or
the result is destroyed. Do not start another operation on the same
connection during that time. Do one of these instead:

* Finish the stream before the next operation.
* Materialize the result with `execute` or `materialize`.
* Open another connection from the same `Database`.

A streaming result supports one sequential pass. Materialize it when you need
to iterate more than once.

## Fix appender row errors

An appender validates a row when `endRow` runs. Too few or too many appended
columns fail at the row boundary. Keep each row append in one small
procedure, append fields in table-column order, and inspect an external table
with `newTableDescription` before loading into it.

Always call `close` after successful input. It flushes pending appender state
and reports native errors that did not surface earlier.

## Use a bounded diagnostic sequence

When a query fails:

1. Save the complete exception type and message.
2. Run the smallest SQL statement that still fails.
3. Print the result or table metadata.
4. Replace inferred SQL types with explicit casts.
5. Reproduce the operation on one connection.
6. Add streaming, threads, or custom callbacks one at a time.

This separates SQL behavior from wrapper ownership and concurrency behavior.
"""

nbSave
