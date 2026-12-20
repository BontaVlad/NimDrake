import nimib, nimibook
import ../cookbook_theme

nbInit(theme = useCookbook)

nbText: """
# Advanced Recipes

Recipes for when plain SQL is not enough: load data fast, build queries from
Nim code, call Nim from SQL, and run work across threads.

* [Loading Data Fast](bulk_insert.html): insert many rows with `appendRows`
  and the appender.
* [Prepared Statements](prepared_statements.html): prepare once, run many
  times with different values.
* [Query DSL](query_dsl.html): write queries with Nim syntax.
* [User-Defined Functions](user_defined_functions.html): scalar, aggregate,
  and table functions written in Nim.
* [Query Nim Data with SQL](in_memory_data.html): expose results and Nim data
  as views.
* [Replacement Scans](replacement_scans.html): turn unknown table names into
  table-function calls.
* [Threads and Concurrency](concurrency.html): many connections, threads, and
  write conflicts.
* [Long-Running Queries](long_running_queries.html): step through a query,
  watch progress, and cancel it.
* [Arraymancer Tensors](tensors.html): query Arraymancer tensors with SQL
  (optional feature).
"""
nbSave
