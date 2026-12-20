import nimib, nimibook
import ../cookbook_theme

nbInit(theme = useCookbook)

nbText: """
# Basics

Start here. These chapters cover the everyday path: install NimDrake, open a
database, run SQL, read the results, and keep changes safe with transactions.

* [Installation](installation.html): install the package and run a first query.
* [Databases and Connections](database_and_connections.html): in-memory and
  file databases, settings, read-only mode.
* [Running Queries](query_execution.html): run SQL, pass parameters, query
  CSV and Parquet files.
* [Reading Results](working_with_results.html): print, get one value, read
  rows as objects, read columns.
* [Transactions](transactions.html): commit or roll back a group of changes.
* [Tables from Nim Types](schema_creation.html): create tables and enums from
  Nim types, inspect tables.
* [Errors and Troubleshooting](troubleshooting.html): read error messages and
  fix common problems.
"""
nbSave
