<div align="center">
  <picture>
    <source media="(prefers-color-scheme: light)" srcset="drake-svg-light-theme.svg">
    <source media="(prefers-color-scheme: dark)" srcset="drake-svg-dark-theme.svg">
    <img alt="NimDrake logo" src="drake-svg-light-theme.svg" height="200">
  </picture>
  <br>
  <a href="https://github.com/BontaVlad/NimDrake/actions/workflows/tests.yml"><img src="https://github.com/BontaVlad/NimDrake/actions/workflows/tests.yml/badge.svg?branch=main" alt="Tests"></a>
  <a href="https://github.com/BontaVlad/NimDrake/actions/workflows/docs.yml"><img src="https://github.com/BontaVlad/NimDrake/actions/workflows/docs.yml/badge.svg?branch=main" alt="Docs"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-green" alt="License: MIT"></a>
  <img src="https://img.shields.io/badge/status-pre--alpha-blue" alt="Status: pre-alpha">
</div>

# NimDrake

NimDrake is a [Nim](https://nim-lang.org/) binding for
[DuckDB](https://duckdb.org/), an analytical SQL database that runs inside your
program, with no server to set up. Query your own Nim data and get typed Nim
values back:

```nim
import nimdrake

type
  Sale = object
    region: string
    amount: float
  Total = object
    region: string
    total: float

let sales = @[
  Sale(region: "north", amount: 120.0),
  Sale(region: "south", amount: 80.0),
  Sale(region: "north", amount: 45.5)]

let con = newDatabase().connect()   # in-memory database
con.register(sales, name = "sales") # the seq is now a SQL view

let totals = con.execute("""
  SELECT region, sum(amount) AS total
  FROM sales GROUP BY region ORDER BY region
""").toSeq(Total)

for t in totals:
  echo t.region, ": ", t.total
```

```text
north: 165.5
south: 80.0
```

**Documentation:** [Cookbook](https://bontavlad.github.io/NimDrake/cookbook/cookbook.html) (recipes) |
[API reference](https://bontavlad.github.io/NimDrake/theindex.html) |
[Changelog](CHANGELOG.md)

> NimDrake is pre-alpha: APIs and behavior can still change.

## Features

- **Queries:** materialized and streaming results, prepared statements, scripts,
  transactions, and a per-connection statement cache (on by default).
- **Fast reads:** typed views over DuckDB's own column buffers, without copying
  primitive columns.
- **Nim types:** rows as objects or tuples, tables created from Nim types, and
  nested lists, maps, structs, unions, decimals, UUIDs, and 128-bit integers.
- **Nim data in SQL:** query a `seq` of objects, an earlier result, or your own
  source as a view.
- **Extend DuckDB in Nim:** scalar, aggregate, and table functions, casts,
  replacement scans, and `COPY` file formats.
- **Query DSL:** SQL generated at compile time from Nim syntax.
- **Query profiles:** DuckDB's profile of a query as Nim objects, printable
  one operator per line, with wall time, CPU time and rows per operator.
- **Optional:** [Apache Arrow](#arrow) import and export, and
  [Arraymancer](#arraymancer) tensors as views.

## Installation

| | Supported |
|---|---|
| Nim | 2.2.6 or newer |
| DuckDB | 1.5.6 (default) and 2.0.1 |
| Linux | amd64, arm64; 32-bit ARM by [cross-compiling](#cross-compiling) |
| macOS | Intel and Apple Silicon |
| Windows | amd64, arm64 |

CI runs the test suite with both DuckDB versions on Linux and Windows (amd64).
The macOS jobs are paused until GitHub has enough Mac runners again.

NimDrake is not in the Nimble package list yet, so install it from its address:

```bash
nimble install https://github.com/BontaVlad/NimDrake
```

To use it in a project, add this to your `.nimble` file:

```nim
requires "https://github.com/BontaVlad/NimDrake"
```

### DuckDB library

The installation downloads the DuckDB library for your platform and verifies its
SHA-256 checksum. Set `DUCKDB_VERSION` to install 2.0.1 instead of 1.5.6:

```bash
DUCKDB_VERSION=2.0.1 nimble install https://github.com/BontaVlad/NimDrake
```

DuckDB 1.x cannot open database files created by DuckDB 2.x. DuckDB 2.x can
read and write files created by 1.x.

On Linux and macOS, your programs find the library by themselves. On Windows, put
the package's `include` directory on `PATH`, or copy `duckdb.dll` from it beside
your executable. `nimble path nimdrake` prints the package directory.

### Optional features

Each feature needs one more package in your `.nimble` file and one define:

| Feature | Package | Define |
|---|---|---|
| [Arrow](#arrow) | `"narrow >= 0.1.0"` | `features.nimdrake.arrow` |
| [Arraymancer](#arraymancer) | `"arraymancer >= 0.7.33"` | `features.nimdrake.tensor` |

For example, for Arrow:

```nim
# app.nimble
requires "https://github.com/BontaVlad/NimDrake", "narrow >= 0.1.0"
```

```nim
# config.nims, next to app.nimble
switch("define", "features.nimdrake.arrow")
```

#### Arrow

Streams results as Arrow record batches, and makes Arrow tables queryable from
SQL. It needs Arrow GLib 24 or newer (`arrow-glib`, `arrow-dataset-glib`, and
`parquet-glib`), which [`narrow`](https://github.com/BontaVlad/narrow) finds
through `pkg-config`.

```nim
import narrow

let stmt = con.newStatement("SELECT * FROM range(100) AS t(i)")
for batch in con.executeStreaming(stmt).toArrowStream():
  echo batch.schema
```

`con.register(newArrowSource(table, con), name = "people")` goes the other way.
See the [Arrow recipe](https://bontavlad.github.io/NimDrake/cookbook/datatypes/arrow_results.html).

#### Arraymancer

Adds `registerTensor`, which exposes a tensor as a view. See the
[tensors recipe](https://bontavlad.github.io/NimDrake/cookbook/advanced/tensors.html).

### Cross-compiling

DuckDB publishes no library for some platforms, such as 32-bit ARM boards
(Raspberry Pi 2, BeagleBone Black). From a clone of this repository, NimDrake
builds DuckDB and your program for them on a Linux machine, with
[zig](https://ziglang.org/) as the C and C++ compiler. The targets are in
`tools/cross/targets.txt`; `linux-armv7` is 32-bit ARM with hardware floating
point (Debian `armhf`) and glibc 2.31 or newer. It needs zig, cmake, ninja and
`llvm-strip`.

```bash
just build-duckdb 2.0.1 linux-armv7                  # once per DuckDB version
nim c -d:nimdrakeTarget=linux-armv7 -d:release app.nim
```

Copy `app` and `src/include/linux-armv7/libduckdb.so` to the board, into the
same directory: the program looks for the library beside itself. The
extensions core_functions, parquet, json, icu and tpch are built in, since none
can be downloaded for these platforms.

Where Nim's `int` is 32 bits:

- Read BIGINT values as `int64`. Reading one into an `int`, or passing it to a
  function parameter declared `int`, raises `RangeDefect` when it does not fit.
- `infinity` of `DATE`, `TIMESTAMP_S` and `TIMESTAMP_MS` (and `-infinity` of
  `DATE` and `TIMESTAMP_MS`) raise `ValueError`, because `std/times` cannot
  represent them.
- `DecimalType` works, from a patched copy of the `decimal` package in
  `src/compatibility/vendor/decimal`. Import it through NimDrake, not with
  `import decimal`.

## Usage

The examples below use an open connection:

```nim
let db = newDatabase()                  # in memory
let con = db.connect()
```

To use a file or change DuckDB's settings:

```nim
import std/tables

let fileDb = newDatabase("mydb.duckdb")
let configuredDb = newDatabase(
  newConfig({"threads": "4", "memory_limit": "2GB"}.toTable))
```

### Run queries

```nim
con.execute("CREATE TABLE people (id BIGINT, name VARCHAR, active BOOLEAN)")
con.execute("INSERT INTO people VALUES (?, ?, ?)", (1'i64, "Alice", true))

echo con.execute("SELECT * FROM people")
```

```text
┌────────────┬───────────────┬────────────────┐
│     id     │     name      │     active     │
├────────────┼───────────────┼────────────────┤
│     1      │     Alice     │     true       │
└────────────┴───────────────┴────────────────┘
```

`executeMany` runs one statement over many rows, and `executeScript` runs several
statements:

```nim
con.executeMany("INSERT INTO people VALUES (?, ?, ?)", [
  (2'i64, "Bob", false),
  (3'i64, "Carol", true)])

for result in con.executeScript("CREATE TABLE a (i INT); INSERT INTO a VALUES (1); FROM a"):
  echo result
```

See the [prepared statements recipe](https://bontavlad.github.io/NimDrake/cookbook/advanced/prepared_statements.html)
for reusing a statement and for the statement cache.

### Read results

Decode rows into tuples or objects:

```nim
for (id, name) in con.execute("SELECT id, name FROM people").rows((int64, string)):
  echo id, " ", name
```

Or read whole columns, which is the fastest way. Results arrive in chunks, and
each column is a view over DuckDB's buffer:

```nim
let result = con.execute("SELECT i, i * i AS square FROM range(5) AS t(i)")

for chunk in result:
  let squares = chunk.bindAs(1, DuckType.BigInt)
  for i in 0 ..< squares.len:
    echo squares[i]
```

For numeric scans, `rawData` gives an `openArray` over the buffer. Passing
those to a proc is the fastest loop (no per-row checks; a NULL row's value is
unspecified, so check `valid(i)` if the column can hold NULLs):

```nim
proc revenue(price, disc: openArray[float64]): float =
  for i in 0 ..< price.len: result += price[i] * (1.0 - disc[i])

var total = 0.0
for chunk in con.execute("SELECT price, discount FROM sales"):
  total += revenue(chunk.bindAs(0, DuckType.Double).rawData,
                   chunk.bindAs(1, DuckType.Double).rawData)
```

`con.execute` fetches the whole result before the loop starts; for large
scans, `con.executeStreaming(statement)` hands over each chunk as DuckDB
produces it, which keeps the data in cache. Likewise `con.all(T, sql)` builds
the whole result as a `seq[T]`, while `for row in con.stream(T, sql)` decodes
one chunk at a time.

Nested columns have typed views too:

```nim
for chunk in con.execute("SELECT [1, 2, 3] AS numbers"):
  let numbers = chunk.vector(0).bindAs seq[int32]
  echo numbers[0]                         # copies the row into a seq
  for n in numbers.borrowList(0):         # reads it in place
    echo n
```

The [complex types recipe](https://bontavlad.github.io/NimDrake/cookbook/datatypes/complex_types.html)
covers maps, arrays, structs, and unions.

### Stream large results

Streaming holds one chunk at a time instead of the complete result:

```nim
let stmt = con.newStatement("SELECT i FROM range(1_000_000) AS t(i)")

var count = 0
for chunk in con.executeStreaming(stmt):
  count += chunk.bindAs(0, DuckType.BigInt).len
echo count
```

Read the stream to the end, or let it go out of scope, before you run another
query on the same connection. DuckDB 2.x refuses the second query; 1.x runs it
and closes the stream, and the next read from the stream raises.

### Insert many rows

An appender is much faster than `INSERT` statements:

```nim
let appender = con.newAppender("people")
for i in 4 .. 100_000:
  appender.append(int64(i))
  appender.append("person_" & $i)
  appender.append(true)
  appender.endRow()
appender.close()
```

### Transactions

The block commits when it finishes and rolls back if it raises:

```nim
con.transaction:
  con.execute("INSERT INTO people VALUES (999, 'inside', true)")
```

### Profile a query

`profileQuery` runs a query and returns DuckDB's profile; printing it shows
one operator per line with its rows, time and details such as pushed-down
filters (the profile readers need DuckDB 2.x):

```nim
let p = con.profileQuery("SELECT count(*) FROM 'events/*.parquet' WHERE kind = 'click'")
echo p                        # QUERY latency=0.0305s cpu=0.5084s, then the operators
echo p.cpuTime / p.latency    # threads the query kept busy
for scan in p.find("TABLE_SCAN"):
  echo scan.rows, " rows in ", scan.timing, " s"
echo con.statementCacheStats  # hits, misses, evictions of the statement cache
```

## Extend DuckDB

Register an ordinary Nim proc as a DuckDB scalar function:

```nim
proc multiply(a, b: int64): int64 = a * b

con.registerScalar(multiply)
echo con.execute("SELECT multiply(3::BIGINT, 7::BIGINT)")
```

For large scans, `registerScalarColumns` passes whole column vectors to your proc
instead of one row at a time:

```nim
proc triple(a: Vector[DuckType.BigInt], result: var Vector[DuckType.BigInt]) =
  for i in 0 ..< result.len:
    result[i] = a[i] * 3

con.registerScalarColumns("triple", triple)
echo con.execute("SELECT sum(triple(i)) FROM range(1000000) t(i)")
```

Register a closure iterator as a table function:

```nim
iterator countToN(count: int): int {.closure.} =
  for i in 0 ..< count:
    yield i

con.registerTableFunction(countToN)
echo con.execute("SELECT * FROM countToN(5)")
```

Add your own file format for `COPY ... TO`. `open` returns the state of one
copy, `write` gets each chunk, and `close` runs at the end:

```nim
type TsvFile {.acyclic.} = ref object
  file: File

proc openTsv(ctx: CopyContext): TsvFile =
  TsvFile(file: open(ctx.filePath, fmWrite))

proc writeTsv(tsv: TsvFile, chunk: DataChunk) =
  let ids = chunk.bindAs(0, DuckType.BigInt)
  let names = chunk.bindAs(1, DuckType.Varchar)
  for i in 0 ..< ids.len:
    tsv.file.writeLine($ids[i] & "\t" & names[i])

proc closeTsv(tsv: TsvFile) =
  tsv.file.close()

con.registerCopyTo("tsv", openTsv, writeTsv, closeTsv)
con.execute("COPY (SELECT 1::BIGINT, 'duck') TO 'ducks.tsv' (FORMAT tsv)")
```

Scalar functions also accept enums, decimals, sequences and objects, and an
`openArray[T]` as last parameter takes any number of arguments.
`registerScalarOverloads` puts several procs under one SQL name.

Use named tuples for table functions with multiple output columns. Use
`Option[T]` parameters or return values for nullable values. See the
[user-defined functions cookbook](https://bontavlad.github.io/NimDrake/cookbook/advanced/user_defined_functions.html)
for more examples.

## Query DSL

The `nimdrake/dsl/queries` module provides a `query(con):` macro that generates
prepared SQL from a Nim-looking block:

```nim
import nimdrake/dsl/queries

con.execute("CREATE TABLE customer (id INTEGER, name VARCHAR)")
con.execute("CREATE TABLE orders (id INTEGER, customer_id INTEGER, amount DOUBLE)")

let result = query(con):
  select customer(name, t2.amount)
  join orders() on t1.id == t2.customer_id
  where t1.id == ?(1)
```

The [query DSL cookbook](https://bontavlad.github.io/NimDrake/cookbook/advanced/query_dsl.html)
documents inserts, updates, deletes, grouping, joins, parameters, and raw SQL
splices.

## Development

Clone the repository, then use [just](https://github.com/casey/just):

```bash
nimble install --depsOnly   # dependencies, including the test tools
just fetch-lib              # DuckDB into src/include/ (honors DUCKDB_VERSION)
just test 8                 # all tests, 8 at a time
```

Other useful commands:

| Command | Purpose |
|---|---|
| `just test 8 --features=arrow` | Include the Arrow tests |
| `just --set mode release test 8` | Test a release build, without sanitizers |
| `just cookbook` | Build the cookbook, running every example |
| `just cookbook-arrow` | The same, including the Arrow examples |
| `just checkdocs` | Check that every exported symbol is documented |
| `just docker-test` | Run the tests in a clean Ubuntu container |
| `just generate` | Regenerate the C bindings (needs `nimble install futhark`) |
| `just build-duckdb 2.0.1 linux-armv7` | Cross-build DuckDB for a [target](#cross-compiling) |
| `just cross-test linux-armv7 user@board` | Run the tests on a board over SSH, one at a time |

Debug tests run with AddressSanitizer where the platform supports it. The cookbook
needs PCRE1 on Linux (`libpcre3` on Ubuntu 24.04). The `justfile` documents more
options, and [PERFORMANCE.md](PERFORMANCE.md) explains benchmarking and profiling.

### Releasing

1. In a pull request, set `version` in `nimdrake.nimble` and move the entries under
   "Unreleased" in [CHANGELOG.md](CHANGELOG.md) to a section for that version.
2. When it is merged and CI on `main` is green, run `just release` to check
   everything and preview the notes.
3. Run `just release publish`. It creates the `v` tag and the GitHub release, and
   checks that Nimble can install the new version.

## License

NimDrake is released under the [MIT License](LICENSE).

## Acknowledgements

- [DuckDB.jl](https://github.com/duckdb/DuckDB.jl), the Julia client: partial inspiration
- [Futhark](https://github.com/PMunch/futhark): generates the C bindings
- [nint128](https://github.com/rockcavera/nim-nint128) and
  [decimal](https://github.com/inv2004/nim-decimal): 128-bit integers and decimals
- [terminaltables](https://github.com/xmonader/nim-terminaltables): table display
- [uuid4](https://github.com/vtbassmatt/nim-uuid4): UUID support
