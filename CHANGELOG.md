# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Changed

- Typed fetch (`all`, `toSeq`, `toSeqInto`) decodes objects a column at a
  time when every field is a scalar, enum or `DateTime`, or an `Option` of
  one, and no longer copies a column view per cell: about 1.6x fewer
  instructions per row decoding TPC-H `customer`, and an orders table with a
  DATE, an ENUM and nullable columns 1.46x faster.
- `items` over a fixed-width vector without a NULL mask reads the buffer
  directly.
- The per-connection statement cache is on by default
  (`DefaultStatementCacheSize`, 32 statements): repeating a parameterized
  query (`con.all(T, sql, args)`, the `query` DSL) no longer re-prepares it,
  about halving its cost. A kept plan can miss a replaced macro, a view
  that reads no table, new files matching a glob, or `SET VARIABLE`; call
  `clearStatementCache` after such a change, or set `statementCacheSize = 0`.
- The `query` DSL runs SQL without parameters directly, and with parameters
  through `execute(con, sql, args)`, so it uses the statement cache.
- The DuckDB 1.5 release NimDrake installs by default and tests in CI is
  1.5.6 (was 1.5.4), the latest patch of the 1.5 line, which DuckDB supports
  until March 2027. `DUCKDB_VERSION=2.0.1` still selects DuckDB 2.0 LTS.
- Faster hot paths, measured against the same work through the raw C API on
  DuckDB main (NimDrake time before -> after): streaming rows 1.55x, nested
  LIST/STRUCT decode 1.86x, table functions over Nim iterators 2.03x, UUID
  columns 1.84x, `toCsv` 1.45x; `withProfiling` adds about 40% less time.
- `register(seq)` stores its snapshot column by column in DuckDB's own
  format (decimals as scaled integers, timestamps as microseconds, strings
  checked once), so scanning the view is 4.8x faster and registering it 2x
  faster. A value its column cannot hold (for example a decimal wider than
  its `duckDecimal` width) now raises `ValueError` from `register` instead
  of failing the query that reads the view.
- `Vector[kt]`'s `[]`, `[]=` and `valid` are templates with an inline bounds
  check (still raising `AssertionDefect`): a proc that can raise made Nim
  test its error flag after every element. Code that took one of them as a
  proc value needs a lambda.
- Benchmarks: the scenario suite (`benchmarks/scenarios/sc_*.nim`) replaces
  the Criterion `bench_*.nim` files. Each NimDrake case runs next to the same
  work through the raw C API, plain SQL or a DuckDB built-in. `just benchmark`
  runs it and ranks the cases by their ratio to that floor; new
  `just benchmark-compare` and `just benchmark-ab` compare result
  directories and A/B a git ref. `benchmark-arrow`, `benchmark-ffi` and
  `benchmark-profile-suite` are gone. `PERFORMANCE.md` replaces
  `BENCHMARKING.md`.

### Added

- A CI benchmark gate (`.github/workflows/bench.yml`): on PRs touching
  `src/**` or `benchmarks/**`, or labeled `perf`, it builds the PR and its
  base with the same benchmark code, runs the light suite
  (`benchmarks/scenarios/ci_suite.txt`) in interleaved rounds, and compares
  each case's ratio to its floor. A case fails only after a 10-round
  confirmation run; `perf-regression-accepted` downgrades a failure, and
  `BENCH_MODE` starts as `report` for now. A nightly A/A run records the
  noise. The scenario harness takes `--cases a,b,c` to run named cases, and
  `just benchmark-ci` runs the gate locally.
- `-d:nimdrakeStats` times each phase of a query on the calling thread:
  DuckDB preparing, executing and handing over result chunks, and NimDrake
  decoding them in typed fetch. `fetchStats()` returns the times and counts
  (statements, queries, chunks, rows), and `resetFetchStats()` zeroes them.
  Without the define the hooks compile to nothing.
- `decodesColumnwise(T)` says at compile time whether typed fetch decodes `T`
  a column at a time, and `columnwiseBlocker[T]()` names the field that
  stops it. `-d:nimdrakeDecodeHints` prints a compiler hint for every type
  fetched a row at a time.
- Query profiles you can read: `con.profileQuery(sql)` runs a query and
  returns its profile, `echo profile` prints one line per operator (rows,
  time, filters, row groups), and `operators`, `find`, `name`, `operatorType`,
  `rows`, `timing`, `extraInfo`, `latency`, `cpuTime` and `queryMetrics` read it.
  `cpuTime / latency` shows how many threads a query kept busy. They need
  DuckDB 2.x: on DuckDB 1.x they return zeros (read `metrics` directly).
- `withProfiling(con, metrics)` chooses the metrics DuckDB collects
  (`tracked_metrics` patterns) and restores the earlier choice; `con.explain(sql)` returns a query's plan
  without running it.
- `con.statementCacheStats` reports the statement cache's hits, misses,
  evictions, size and capacity; `resetStatementCacheStats` zeroes them.
- `ColumnView.readCell(kt, i)`: reads one cell like `bindAs(kt)[i]` without
  copying the chunk reference, for per-cell reads in a loop (scalar kinds).
- Cross-compilation for platforms DuckDB publishes no library for, starting
  with 32-bit ARM (`linux-armv7`): `just build-duckdb` builds DuckDB with zig,
  `-d:nimdrakeTarget` builds a program for the target, and `just cross-test`
  runs the test suite on a board over SSH.
- `DecimalType` on 32-bit platforms, from a vendored copy of the `decimal`
  package patched for mpdecimal's 32-bit configuration.
- `toJsonString(QResult[Materialized])` writes the same text as
  `$toJson(...)` without building a `JsonNode` tree: 4.3x faster on 15k
  TPC-H customers, faster than DuckDB's own `COPY ... (FORMAT JSON)`.
- Low-level helpers for generated callbacks: `readValidUnchecked` and
  `storeUnchecked` (no bounds or NULL checks; the caller guarantees both),
  `readAtUnchecked`, `bufferVector` (a `Vector[kt]` over a plain buffer) and
  `isValidUtf8` (DuckDB's VARCHAR rule).

### Fixed

- `DataChunk.setSize` raises `ValueError` beyond `VECTOR_SIZE`. DuckDB does not
  report it (1.x stores the size, 2.x keeps the old one), so
  `newDataChunk(name, seq)` with more values wrote past its buffer.
- Binding, appending and writing `TimeInterval` values dropped their weeks,
  milliseconds and nanoseconds.
- On 32-bit platforms: intervals of an hour or more overflowed, decoding
  intervals and `int`/`uint` parameters of scalar, aggregate and table
  functions did not compile, and DuckDB's ±infinity dates ended in an
  `OverflowDefect`.
- Builds with `--strings:sso` (Nim 2.4): ENUM types (and STRUCTs or
  `register(seq)` tables with an enum field) came out `Invalid`, STRUCT values
  built from a `NimValue` could get wrong field names, and `execute`/
  `newStatement` read short SQL text from freed stack memory. `uuid4` is
  taken from a patched vendored copy there, since the package does not
  compile under SSO.
- Cast functions and replacement scans no longer crash intermittently when
  DuckDB calls them from several threads at once: their shared state was
  reference-counted non-atomically on every call; it is now borrowed.
- `DecimalType` values in scientific notation were encoded wrongly for
  DECIMAL columns (`1e30` became 130): `toDuckDecimal` reads the decimal's
  digits and exponent directly.

### Removed

- The exported `Query` → `cstring` converter (`toBase`). It returned a pointer
  into its own by-value argument, which dangles under `--strings:sso`; use
  `string(query).cstring` while the `Query` is alive.

## [0.1.0] - 2026-12-24

### Added

- Zero-copy query results (`QResult`) with typed column views, streaming
  execution, `DataChunk`/`Vector` helpers and a `DataFrame` conversion.
- High-level helpers for queries, schema inspection, extensions and
  connections, plus a compile-time query DSL and transactions.
- Struct mapping between Nim objects and DuckDB composite types, including
  `createType`, enum/union/alias support and chunk-wise row decoding.
- User-defined scalar functions, aggregate functions, table functions,
  replacement scans and table scans.
- Optional Arrow support through `narrow` and optional Arraymancer tensor
  registration through `registerTensor`.
- Automatic download and SHA-256 verification of the DuckDB native library at
  `nimble install` time, with support for DuckDB 1.5.4 and 2.0.1
  (`DUCKDB_VERSION`).
- `executeMany`, `executeScript` and the `statements` iterator for running one
  statement over many rows and scripts with several statements.
- `profile` and `withProfiling` to read DuckDB's query profile as a tree.
- `registerCast` for custom casts between DuckDB types.
- `registerScalarColumns` for scalar functions that work on whole column
  vectors.
- Scalar functions accept and return enums, decimals, sequences and objects,
  take a variable number of arguments (`openArray[T]` as the last parameter),
  and can share one SQL name through `registerScalarOverloads`.
- `registerCopyTo` and `registerCopyFrom` for custom `COPY` file formats.
- `newArrowSource` registers Arrow data and converts it only as it is scanned.
- `statementCacheSize` and `clearStatementCache`: an opt-in, per-connection
  cache of prepared statements for SQL that runs repeatedly with arguments.
- Reading and displaying `BIT`, `BIGNUM`, `TIME_NS` and `GEOMETRY` values.
  `VARIANT` columns show a placeholder; cast them to `JSON` or `VARCHAR` in SQL.
- Cookbook and API documentation, plus CI on Linux, macOS and Windows covering
  the test suite, docs and the Arrow feature.

### Changed

- Nim 2.2.6 or newer is required.
- A wrong number of query arguments raises `ValueError` ("expected N arguments,
  got M") instead of `OperationError`.
- `appendRows` inserts all rows or none: an error part-way no longer leaves the
  earlier rows in the table.
- The `complex` module is now called `nested`, because it hid Nim's own
  `std/complex` from other packages. `import nimdrake` is not affected.
- Registered Nim sequences are scanned by several threads at once.
- Reading timestamps is about 4 times faster and reading decimals about 12 times
  faster.
- `appendRows` writes plain objects column by column when the table columns match
  the field types, which is about 1.5 times faster for large inputs.
- NimDrake is installed as a library only; no executable is installed.
- `Database` handles can now be shared safely between threads.
- Nim 2.4 builds register DuckDB worker threads with Nim's allocator and
  support debug/release and ORC/ARC allocator configurations.
- The vendored DuckDB lookup falls back to a system installation when no
  library is present under `src/include/`.
- Arrow GLib linking is delegated to `narrow`.

### Fixed

- Index errors and other defects raised inside user-defined functions become
  DuckDB errors instead of ending the process.
- Arguments from an earlier execution no longer leak into the next one when a
  prepared statement is reused.
- `TIMETZ`, `TIMESTAMPTZ` and `TIMESTAMPTZ_NS` columns can be read as
  `ZonedTime`; nanosecond values out of range raise `ValueError`.
- Writing `BIT` values uses DuckDB's storage format; an empty or malformed bit
  string raises `ValueError`.
- `duckDecimal`, `sqlName` and `sqlDefault` field pragmas work on Nim 2.2.
- `DecimalType` works on ARM, including Apple Silicon, instead of raising.
- Installing on Windows from an MSYS2 shell downloads DuckDB correctly, and a
  failed download prints its cause.
- `sqlName` is respected when a struct value is read into an object.
- Tensor registration works again, including for slices and transposed tensors.
- Asserts and test failures now fail the build; NULL string and blob cells
  read as empty instead of dereferencing garbage.
- UUID byte order, `TIMESTAMPTZ` UTC conversion and other temporal codecs.
- Blob and time user-defined function paths.
- Memory leaks, double-destroy bugs, move-only result types and error paths
  that freed handles still held by the caller.
- ORC finalizers releasing managed fields, Arrow export ownership and empty
  Arrow tables keeping their columns.
- Windows test execution and MSYS2 prefix detection.
