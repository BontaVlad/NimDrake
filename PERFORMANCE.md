# NimDrake Performance Guide: Benchmarking and Profiling

This guide explains how to measure NimDrake's speed and find out where the time
goes. Every command here has been run on the reference machine (§2). Each
section says what to do, why, and how to read the output. Worked examples use
real numbers from this repository.

Book references point to the printed page numbers of:

- **Bakhvalov**: Denis Bakhvalov, *Performance Analysis and Tuning on Modern
  CPUs* (2024).
- **Fabian**: Richard Fabian, *Data-Oriented Design* (2nd ed., 2018).

## 1. Principles

- **Active benchmarking.** A number without an explanation is not a result.
  For every measurement, find the mechanism: which code runs, which counters
  change, and why. In Ousterhout's words, quoted by Bakhvalov: "Performance
  measurements should be considered guilty until proven innocent."
  (Bakhvalov §2.7, p. 35.)
- **Know what the measurement contains.** A profile of a process covers
  everything the process does, including startup (§6.2).
- **Know who owns the time.** A shared library is not an owner. Time inside
  `libduckdb.so` can be caused by the way NimDrake calls DuckDB. Time inside
  our own binary can belong to the Nim runtime or to a vendored library (§6.3).
- **The code is the truth.** When the source is available, answer from it:
  NimDrake, DuckDB at the exact linked version, Nim's standard library,
  vendored packages. Docs, comments, old reports and memory are not evidence.
  A profile shows *what* runs; the code shows *why*. Cite `file:line`, say
  which parts were read in the code and which are still inferred, and test
  the prediction the code makes before calling it confirmed (§7.1).
- **Change one thing at a time,** and keep a change only if a measurement on
  the timing build (§4.1) shows that it helps.

### 1.1 The investigation method

The prepared-statement slowdown (§7) was solved in five steps. Use the same
order for any surprising number:

1. **A measurement shows what happens.** CPU/wall = 1.0: the query runs on
   one thread (§6.1).
2. **A profile shows where.** The main thread runs the whole pipeline itself
   (§6.4).
3. **The source code shows why.** DuckDB's parallelism check never sees the
   table scan (§7.1).
4. **The code's prediction is tested.** With insertion order off, the query
   runs in parallel again (§7.1).
5. **GitHub shows whether it is already known.** It was, and it is fixed
   upstream, but not yet in a release (§7.1). For a suspected DuckDB bug,
   search duckdb/duckdb issues and PRs, and check DuckDB `main`.

Each step narrows the question for the next. A measurement alone gives no
mechanism, and source reading alone gives no proof.

## 2. The machine

Record the environment with every result. Numbers from different machines or
build modes are not comparable.

```sh
git rev-parse HEAD
nim -v | head -1
ls -la /usr/lib/libduckdb.so*          # which DuckDB is linked (§3.2)
cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor
cat /sys/devices/system/cpu/cpufreq/boost
cat /proc/sys/kernel/perf_event_paranoid
uptime                                  # load average before and after
ps -eo pcpu,comm --sort=-pcpu | head -6 # what else is running
```

Reference machine: AMD Ryzen 9 5950X (Zen 3, 16 cores / 32 threads, SMT on),
Arch Linux, governor `performance`, boost on, THP `always`, Nim 2.4.5, system
DuckDB 2.0.1.

**Noise.** Run benchmarks on a quiet machine, one at a time. Never build or
profile while timing: DuckDB uses every core (32 threads here), so anything
else running steals CPU from it. Frequency scaling and other threads are the
main sources of noise (Bakhvalov §2.1, p. 24). Boost and SMT stay on here; turn
them off only on purpose, and say so in the result.

## 3. Setup

### 3.1 perf permissions

`kernel.perf_event_paranoid` controls what an unprivileged `perf` can see:

| Value | What works |
|---|---|
| 2 (Arch default) | Your own processes, user space only. Use `-e cycles:u`; a plain `perf record -g` fails. |
| 1 | Also kernel stacks of your own processes. |
| 0 | Also AMD IBS precise sampling (`-e ibs_op//`). Verified on the reference machine. |
| -1 | Also tracepoints, which off-CPU analysis needs. |

```sh
cat /proc/sys/kernel/perf_event_paranoid
sudo sysctl kernel.perf_event_paranoid=0     # for the profiling session
sudo sysctl kernel.perf_event_paranoid=2     # restore afterwards
```

The setting is lost on reboot. Lower it only while you profile.

Check that it works:

```sh
perf record -q -e ibs_op// -c 100000 -o ibs.data -- dd if=/dev/zero of=/dev/null bs=1M count=200
perf record -q -g -o kg.data -- dd if=/dev/zero of=/dev/null bs=1M count=200
perf report -i kg.data --stdio --no-children --sort dso | head
```

### 3.2 DuckDB symbols

`config.nims` links `src/include/libduckdb.so` if it exists and otherwise the
system library. On the reference machine that is `/usr/lib/libduckdb.so`
(DuckDB 2.0.1, Arch package), which is stripped. Arch's debuginfod server has
its debug info, and perf picks it up automatically through `DEBUGINFOD_URLS`:

```sh
file -L /usr/lib/libduckdb.so        # prints the BuildID
debuginfod-find debuginfo <BuildID>  # downloads once (1.2 GB) into ~/.cache/debuginfod_client/
```

With it, perf names DuckDB's internal functions, including inlined ones,
instead of showing one anonymous `libduckdb.so` block.

The Arch build keeps frame pointers, so perf can follow call stacks into
DuckDB without a custom build. You can check that from the debug info, which
records the compiler flags:

```sh
readelf --debug-dump=info <debuginfo file> | grep -m1 DW_AT_producer
# ... -O3 ... -fno-omit-frame-pointer -mno-omit-leaf-frame-pointer ... (GCC 16, LTO)
```

A DuckDB `reldebug` build would only be needed for experiments inside DuckDB
itself.

### 3.3 Tools

| Tool | Used for |
|---|---|
| `perf` | counting events (`perf stat`), sampling (`perf record`), reports |
| `inferno` (`cargo install inferno`) | folding perf stacks into text (`inferno-collapse-perf`), diffing them (`inferno-diff-folded`) |
| `samply` (`cargo install samply`) | the `just samply` recipe |
| `heaptrack`, `valgrind` | allocations; exact instruction counts (callgrind) |

## 4. Builds

### 4.1 Timing build

This is what `just benchmark` builds. Every timing result comes from this
build:

```sh
nim c -d:release --opt:speed --mm:orc -o:nimcache/benchmarks/<name> benchmarks/scenarios/<name>.nim
```

### 4.2 Profiling build

This is the same build plus three flags, in a separate output directory:

```sh
nim c -d:release --opt:speed --mm:orc \
  --debugger:native \
  --passC:-fno-omit-frame-pointer \
  --passC:-mno-omit-leaf-frame-pointer \
  --nimcache:nimcache/profiling/cache-<name> \
  -o:nimcache/profiling/<name> benchmarks/scenarios/<name>.nim
```

| Flag | What it gives perf |
|---|---|
| `--debugger:native` | DWARF debug info with Nim source lines (`#line` directives in the generated C), so `perf annotate` and inlined frames map back to `.nim` files |
| `--passC:-fno-omit-frame-pointer` | every function keeps a frame pointer (`rbp`), so perf can walk the stack cheaply (Bakhvalov §5.4.3, p. 114). Without it, the Nim part of a stack shows as `[unknown]` |
| `--passC:-mno-omit-leaf-frame-pointer` | the same for leaf functions, the ones that call nothing, which are often the hot ones |

The optimization level is unchanged. Even so, check that a speedup found with
the profiling build also holds on the timing build.

## 5. The benchmarks

### 5.1 TPC-H data

`benchmarks/tpch_data.nim` generates TPC-H once with the `tpch` extension
(`CALL dbgen`) into `nimcache/tpch-sf<sf>.duckdb`, or `$NIMDRAKE_TPCH_DB`. Every
run then copies the 8 tables into its own in-memory database (`ATTACH`, then
`CREATE TABLE … AS FROM`, then `DETACH`). That way every query runs against
in-memory tables, the same storage path as data made by `dbgen` in memory. The
copy happens at startup, outside every timed body.

### 5.2 Running one case outside Criterion

Every scenario binary accepts a case name and an iteration count. The run
skips Criterion and loops over just that case, which is what you want to
profile:

```sh
nimcache/benchmarks/sc_fetch --case all_customer_nim -n 1000
```

`--list` prints the cases, `--cases a,b,c` runs just those cases (exact
names), `--only <substring>` runs the matching cases under Criterion, and
`--out <file>` writes their results as JSON.

The startup work (data copy, result checks) still runs first; see §6.2.

### 5.3 Reviewing a benchmark

Ask four questions of every case before trusting its number:

1. **What question does it answer?**
2. **Who owns the time?** NimDrake, the Nim runtime, a vendored library,
   DuckDB's engine, or DuckDB work caused by how NimDrake calls it.
3. **Is the comparison fair?** Same work, same settings, same data.
4. **Is it a realistic use?**

### 5.4 The scenario suite

`benchmarks/scenarios/sc_*.nim` holds one file per area (connect, execute,
fetch, append, stream, files, register, DSL, export, nested, UDFs, misc).
Each file times a NimDrake case next to its **floor**: the same work through
the raw C API (`*_raw`, via `rawc.nim`), plain SQL (`*_sql`), or a DuckDB
built-in (`*_builtin`, `copy_*`). The pairing lives in `rank.py`. Every case
checks at startup that NimDrake and its floor return the same answer.
`harness.nim` keeps each file to about 30 s.

| Command | What it does |
|---|---|
| `just benchmark` | builds every file, runs one round, writes `<file>.r1.json` per file and prints each NimDrake case's ratio to its floor (`ranking.md`) |
| `just benchmark "" 3 <dir>` | three rounds, interleaved over the files, so drift spreads over all cases |
| `just benchmark benchmarks/scenarios/sc_fetch.nim` | one file |
| `just benchmark-compare <base dir> <cand dir> [threshold %]` | compares two result directories case by case; with a threshold, exits 1 on a slowdown larger than it with non-overlapping ranges |
| `just benchmark-ab <file> <git ref> <rounds> <case>...` | builds the file twice, from the ref's `src/` and from the working tree's, with the same benchmark code, and runs them interleaved |
| `just benchmark-ci [git ref] [rounds]` | runs the CI benchmark gate locally: the light suite against `src/` from the ref, with confirmation re-run |

Compare runs with care. Two runs made at different times drift by a few
percent even on a quiet machine: in one comparison, floors that run no
NimDrake code moved 2-5% with non-overlapping 3-round ranges. For an effect
under about 10%, use `just benchmark-ab` with 5 or more rounds, and back the
timing with a counter (`perf stat` instructions or cycles, §6.1) before
calling it real.

### 5.5 CI benchmark gate

`.github/workflows/bench.yml` compares a PR's `src/` with its base in one job.
`benchmarks/scenarios/ci.sh` builds both trees with the working tree's
benchmark code for the scenario files in `benchmarks/scenarios/ci_suite.txt`,
runs their cases and floors in 7 interleaved rounds, and writes one JSON per
side, file and round. `ci_compare.py` computes for each case the change
`(head/floor)/(base/floor)` (median over rounds, 95% bootstrap CI), the raw
head/base ratio and the floor drift.

A case is a FAIL candidate when the median is at least +15%, the per-round
normalized ranges of head and base do not overlap, and the CI lower bound is
above +10%. A median of +5% or more is a WARN, -5% or less an IMPROVED. A
case is noisy when the median of the harness's own CI% exceeds 5% for the
case or its floor on either side: it is reported INCONCLUSIVE, and is a FAIL
candidate only at a doubled bar (median at least +30%, CI lower bound above
+20%, disjoint ranges), so a large regression in a noisy case still fails.
Candidates are
re-run for 10 confirmation rounds, and a case fails only when both runs
agree.

The workflow runs on pull requests touching `src/**` or `benchmarks/**`, or
with the `perf` label (adding `perf` triggers it even if the PR touches
neither); nightly at 03:17 UTC as an A/A run of main against itself, which
records the runner noise and false-failure rate; and by `workflow_dispatch`
with `base` and `rounds` inputs. It uses DuckDB 2.0.1 release only (ratios
differ between builds, and a 2.x TPC-H file cannot be read by 1.5.x) and
caches the TPC-H SF 0.1 file by DuckDB version.

The job summary shows one row per case: `case`, `floor`, base and head times,
`head/base` without floor normalization, normalized change with its CI,
floor drift and verdict, followed by any skipped files. Results are uploaded
as an artifact kept for 30 days.

`BENCH_MODE` is `report` for now: findings are reported but do not fail the
job. Switch it to `gate` after about two weeks of nightly A/A and PR data
show the noise level. A PR labeled `perf-regression-accepted` is downgraded
to report mode; the label is read when the decision step runs, so adding the
label and re-running the job is enough.

Run the same gate locally with `just benchmark-ci main 7`;
`BENCH_MODE=gate` fails on a confirmed regression and `BENCH_SUITE=<file>`
selects another suite file.

## 6. Workflow

### 6.1 Wall time and CPU time

DuckDB runs queries on many threads. A change can make one query finish sooner
and still burn more CPU in total, or the other way round. Measure both. Wall
time comes from Criterion; total CPU time is `task-clock` in `perf stat`.

```sh
perf stat -e task-clock,cycles:u,instructions:u -- <binary> --case <case> -n <N>
```

### 6.2 Leaving startup out

A profile of a process includes its startup. To get the cost of one
iteration, run the case twice with different iteration counts and subtract:

```sh
perf stat -x, -e task-clock -- nimcache/benchmarks/sc_fetch --case all_customer_nim -n 1
perf stat -x, -e task-clock -- nimcache/benchmarks/sc_fetch --case all_customer_nim -n 300
```

Example (measured with the TPC-H benchmark that preceded the scenario suite,
same workload): 599 ms at `-n 1`, 2077 ms at `-n 300`. One iteration costs
(2077 − 599) / 299 ≈ 4.9 ms of CPU, and startup about 594 ms.

The trap: a profile of the `-n 1` run, split by library, looked almost the
same as the `-n 300` run (DuckDB 74%, kernel 13%, libc 8%). It was almost
entirely the TPC-H data copy. Two profiles that look alike may still measure
different work. To profile a case, use enough iterations that startup is
small (`-n 1000` here leaves about 10%), or subtract the profile of the `-n 1`
run.

### 6.3 Who owns the time

Split the samples by library first, then by function:

```sh
perf record -q -F 1999 -o run.data -- <binary> --case <case> -n 1000
perf report -i run.data --stdio --sort dso
perf report -i run.data --stdio --no-children --sort dso,sym --percent-limit 1.5
```

A library is not an owner. In a typed fetch of TPC-H `customer`
(`con.all(Customer, …)`, profiled with the earlier TPC-H benchmark), our own
binary held four owners:

| Symbol | Owner |
|---|---|
| `decodeColumnsInto`, `readAt` | NimDrake |
| `rawAlloc`, `rawDealloc`, `eqsink`, `setLengthStrV2Uninit` | Nim runtime (allocator, string moves and resizes) |
| `mpd_qset_i64` | vendored decimal library (mpdecimal) |
| `customerRows…` | the benchmark's own code |

In the same profile, the top DuckDB function, `VectorStringBuffer::CopyInternal`
(8.7%), is DuckDB code that runs because of how we fetch results (§6.4).

### 6.4 Following a hot function to its callers

Knowing that a function is hot is not enough. You need the path that leads to
it (Bakhvalov §5.4.3, p. 114). Record call stacks, fold identical stacks into
one line with a count, and keep the ones that end in the function:

```sh
perf record -q -F 1999 -g -o cg.data -- <binary> --case <case> -n 500
perf script -i cg.data | inferno-collapse-perf > cg.folded
grep CopyInternal cg.folded | sort -t' ' -k2 -rn | head
```

Each line of `cg.folded` is one stack, outermost frame first and frames
separated by `;`, followed by its sample count. This is the input format of a
flame graph (Bakhvalov §7.5, p. 169), but in text form you can grep.

Example: the stack ending in `CopyInternal`, with inlined C++ frames removed:

```
nextChunk                                 NimDrake (src/qresult.nim)
 duckdb_fetch_chunk                       C API
  QueryResult::FetchRaw
   ChunkRetainedCollection::FetchRaw
    ColumnDataCollection::Scan            reads DuckDB's stored result
     ColumnDataCollectionSegment::ReadVector
      VectorOperations::Copy
       VectorStringBuffer::CopyInternal
        StringHeap::AddBlob -> memcpy     every string copied into a new chunk
```

`duckdb_query` returns a fully materialized result, and every
`duckdb_fetch_chunk` copies the strings out of it again. NimDrake's zero-copy
API (`Vector[kt]`, `rawData`, `DuckStringRef`) avoids only the last copy, from
the chunk into Nim. The two `[unknown]` frames above `nextChunk` in that
profile came from a timing build without frame pointers (§4.2).

## 7. Worked example: streaming vs materialized fetch

Measured 2026-12-29 on DuckDB 2.0.1 (timing build) with a dedicated
benchmark that preceded the scenario suite.

**Hypothesis.** A streaming result skips DuckDB's materialized result
collection and the string copy out of it (§6.4), so fetching is cheaper.

**Design.**

- **Three modes.** `duckdb_query` parses and plans on every call, and
  streaming needs a prepared statement. Comparing just those two would mix
  prepare cost with materialization cost, so there is a third mode:
  - `query_mat`: `duckdb_query`, what `con.execute(sql)` does
  - `prep_mat`: prepared once, `duckdb_execute_prepared`
  - `prep_stream`: prepared once, `duckdb_execute_prepared_streaming`
- **A minimal consumer.** It uses the raw C API and touches each value once
  (string length and first byte, numeric sums) without copying, so the
  differences are DuckDB's.
- **Three data shapes:**
  - `customer`: 15k rows, 5 VARCHAR columns
  - `li_strings`: 600k rows, 3 VARCHAR columns including `l_comment`
  - `li_numeric`: 600k rows, 3 DOUBLE columns (control: no strings)
- **The library level,** to see whether the effect carries through:
  `con.all(Customer, …)` against `executeStreaming(stmt).toSeq(Customer)`.

**Wall time.** Criterion slope in ms; 3 rounds run back to back.

| Case | r1 | r2 | r3 | median |
|---|---:|---:|---:|---:|
| customer query_mat | 2.069 | 2.055 | 2.053 | 2.055 |
| customer prep_mat | 2.080 | 2.062 | 2.062 | 2.062 |
| customer prep_stream | 1.194 | 1.190 | 1.187 | **1.190** |
| li_strings query_mat | 19.63 | 19.46 | 19.46 | **19.46** |
| li_strings prep_mat | 38.26 | 37.92 | 39.25 | 38.26 |
| li_strings prep_stream | 26.25 | 27.76 | 30.01 | 27.76 |
| li_numeric query_mat | 5.70 | 5.73 | 5.83 | **5.73** |
| li_numeric prep_mat | 12.46 | 12.08 | 12.54 | 12.46 |
| li_numeric prep_stream | 13.96 | 13.28 | 14.13 | 13.96 |
| customer typed `all` | 5.12 | 5.21 | 5.54 | 5.21 |
| customer typed stream | 4.65 | 4.65 | 4.21 | 4.65 |

**CPU time per iteration.** Measured with `perf stat -e task-clock`,
(`-n 51` − `-n 1`) / 50. CPU/wall is the average number of busy threads
(Bakhvalov §4.2, p. 78).

| Case | wall ms | CPU ms | CPU / wall |
|---|---:|---:|---:|
| li_numeric query_mat | 5.72 | 16.63 | 2.9 |
| li_numeric prep_mat | 12.46 | 13.30 | 1.1 |
| li_numeric prep_stream | 13.96 | 14.35 | 1.0 |
| li_strings query_mat | 19.46 | 42.49 | 2.2 |
| li_strings prep_mat | 38.26 | 38.42 | 1.0 |
| li_strings prep_stream | 27.76 | 39.39 | 1.4 |
| customer query_mat | 2.06 | 2.93 | 1.4 |
| customer prep_mat | 2.06 | 1.97 | 1.0 |
| customer prep_stream | 1.19 | 1.72 | 1.4 |

**Reading.**

1. **Small, string-heavy result (`customer`).** Streaming is 1.73× faster
   than both materialized modes, and the two materialized modes are equal.
   The hypothesis holds here. Through `toSeq` the gain shrinks to 1.12×,
   because decoding into Nim objects is then most of the time.
2. **Large scans (600k rows).** The prepared modes are about 2× slower than
   `duckdb_query`, and they run on one thread (CPU/wall ≈ 1.0).
   `duckdb_query` keeps 2–3 threads busy. In total CPU, the prepared modes
   are slightly *cheaper*: parallel execution has a cost too
   (Bakhvalov §13.1, p. 287).
3. **Why one thread.** In the `prep_mat` profile, 57% of samples have this
   stack: `duckdb_execute_prepared → PreparedStatement::Execute → … →
   ClientContext::ExecuteTaskInternal → Executor::ExecuteTask → … →
   PhysicalProjection::Execute`, on the main thread. The calling thread runs
   the pipeline itself, and the worker threads do not join in. In the C API
   (`src/main/capi/v1/`, v2.0.1), `duckdb_query` calls `Connection::Query`
   and `duckdb_execute_prepared` calls `PreparedStatement::Execute`. §7.1
   explains, from DuckDB's source, why the second path runs on one thread.
4. **What it means for NimDrake.** `con.execute(sql, args)`, `con.all(T,
   sql, args)` and every statement the cache reuses go through prepared
   statements, so for large scans they may be paying this.

### 7.1 Why DuckDB runs prepared statements on one thread (from the source)

This is read from the DuckDB v2.0.1 source and not yet confirmed by an
experiment. Fetch a file at that tag with
`gh api -H 'Accept: application/vnd.github.raw' "repos/duckdb/duckdb/contents/<path>?ref=v2.0.1"`.

1. **The result collector is chosen when the query starts**
   (`src/execution/operator/helper/physical_result_collector.cpp:21`),
   from the root of the physical plan:
   - insertion order not preserved: `UNORDERED`, parallel
   - otherwise, if `UseBatchIndex` fails: `SOURCE_ORDERED`, one thread
   - otherwise: `BATCH_INDEX_ORDERED`, parallel, and order is kept by tagging
     chunks with batch numbers
2. **`SOURCE_ORDERED` keeps the sink single-threaded**
   (`src/execution/operator/helper/physical_result_sink.cpp:295`,
   `ParallelSink()` returns false). The pipeline scheduler then runs the whole
   pipeline (scan, projection, collect) as one sequential task
   (`src/parallel/pipeline.cpp:128`, `TryGetMaxThreads`).
3. **`UseBatchIndex` needs every source of the plan to support batch indexes**
   (`src/execution/physical_plan/plan_insert.cpp:60`). A table scan does
   (`physical_table_scan.cpp:250`).
4. **A prepared statement runs as `EXECUTE`.** Its plan is wrapped in a
   `PhysicalExecute` (`src/execution/physical_plan/plan_execute.cpp`). That
   operator holds the real plan in its own member `plan` and reports it
   through `GetChildren()`, but leaves the generic `children` list empty
   (`src/include/duckdb/execution/operator/helper/physical_execute.hpp`).
5. **`GetSources()` reads `children`, not `GetChildren()`**
   (`src/execution/physical_operator.cpp:277`): "`if (!IsSink() &&
   children.empty())` … Operator is a source". `PhysicalExecute` is therefore
   taken as the plan's only source. It does not override
   `SupportsPartitioning`, and the default refuses batch indexes
   (`physical_operator.hpp:180`). So `UseBatchIndex` is false, the result is
   `SOURCE_ORDERED`, and the query runs on one thread.
   `OrderPreservationRecursive` (`plan_insert.cpp:17`) also walks `children`,
   so it never sees the scan either and returns "insertion order".
6. **`duckdb_query`** plans the SELECT directly. The root is the projection
   over the table scan, which supports batch indexes, so the result is
   `BATCH_INDEX_ORDERED` and runs in parallel.

So the limit is not about prepared statements or parameters as such. A
wrapper operator hides the real plan from the parallelism check, which looks
like a DuckDB bug.

**Prediction.** With `SET preserve_insertion_order = false`, step 1 returns
`UNORDERED` before the batch-index check runs. The prepared path should then
run in parallel, and `duckdb_query` should stay as it is.

**Confirmed by experiment.** The §7.2 benchmark run with
`NIMDRAKE_PRESERVE_ORDER=false`. Order-off values are from one Criterion
round; the effect is far outside the noise.

| Case (600k rows, `con.all`) | wall ms, order kept | wall ms, order off | CPU/wall, kept → off |
|---|---:|---:|---:|
| numeric, no args | 8.14 | 8.66 | 2.4 → 2.3 |
| numeric, args, cached | 15.19 | 8.59 | 1.0 → 2.4 |
| numeric, args, uncached | 15.78 | 9.07 | 1.1 → 2.2 |
| strings, no args | 97.10 | 97.07 | 1.2 → 1.2 |
| strings, args, cached | 113.39 | 97.08 | 1.0 → 1.2 |
| strings, args, uncached | 120.21 | 98.03 | 0.9 → 1.2 |

**Known upstream (checked 2026-12-29).**

| | What | Status |
|---|---|---|
| duckdb/duckdb#29027 | Issue: "Prepared statements run order-preserving scans single-threaded in v2.0.0 (regression from v1.5.6)". Same pattern: `duckdb_execute_prepared` CPU = wall. | closed 2026-12-08 |
| duckdb/duckdb#28761 | "Remove LogicalExecute and PhysicalExecute": the fix on `main` | merged 2026-11-13 |
| duckdb/duckdb#29319 | "Query PhysicalExecute's plan when deciding how to keep a result's order": the fix on the v2.0 branch. `PhysicalExecute::GetSources()` now returns `plan.GetSources()`, and `OrderPreservationRecursive` looks inside the `EXECUTE`. | merged 2026-12-07 |

- **Affected:** DuckDB 2.0.0 and 2.0.1. v2.0.1 was released on 2026-11-20,
  before the v2.0 fix. There is no 2.0.2 release yet.
- **Not affected:** v1.5.6, according to the issue. Client-API prepared
  statements only go through `EXECUTE` since 2.0.0.
- **A second bug in the same code:** with `preserve_insertion_order` off, a
  prepared statement with `ORDER BY` was collected unordered and came back
  unsorted (#29319). So `SET preserve_insertion_order = false` is not a
  workaround on 2.0.1. It is only a way to test the mechanism, on a query
  without `ORDER BY`.

### 7.2 What it costs NimDrake users

A dedicated benchmark (it preceded the scenario suite), DuckDB 2.0.1, timing
build. Each case calls
`con.all` on a full `lineitem` scan (600k rows), and every case filters on
`l_quantity >= 0`, which keeps every row:

- `noargs`: the filter is a literal, so the query runs through `duckdb_query`
- `args, cached`: the filter is a parameter, so the query is a prepared
  statement, reused from the statement cache (the default)
- `args, uncached`: the same call on a second connection with
  `statementCacheSize = 0`, so the statement is prepared fresh each time

The startup check confirms that all cases return the same rows, that a second
cached call raises the cache's hit count by exactly one, and that the cache-off
connection keeps nothing.

| Case | wall ms (r1 / r2 / r3) | median | CPU ms | CPU / wall |
|---|---|---:|---:|---:|
| numeric, no args | 8.14 / 8.77 / 7.97 | 8.14 | 19.8 | 2.4 |
| numeric, args, cached | 15.19 / 15.64 / 14.99 | 15.19 | 15.5 | 1.0 |
| numeric, args, uncached | 15.78 / 16.10 / 15.35 | 15.78 | 16.7 | 1.1 |
| strings, no args | 97.10 / 97.28 / 96.97 | 97.10 | 116.2 | 1.2 |
| strings, args, cached | 115.47 / 113.24 / 113.39 | 113.39 | 108.3 | 1.0 |
| strings, args, uncached | 120.21 / 121.76 / 118.72 | 120.21 | 108.7 | 0.9 |

**Reading.**

- **Numeric columns.** Adding a query argument makes the same scan 1.87×
  slower. The statement cache is not the cause: cached and uncached both run
  on one thread, and preparing costs about 0.6 ms.
- **String columns.** The slowdown is only 1.17×, because decoding dominates.
  The raw C API reads the same scan in 19.5 ms (§7), while `con.all` takes
  97 ms with CPU/wall 1.2. So about 75 ms is spent on one thread decoding
  1.8M strings into Nim objects, roughly 40 ns per string. That is the
  largest NimDrake-owned cost found so far. Not yet profiled.
- **The 7 ms string gap.** For strings, uncached is about 7 ms slower than
  cached, and the ranges don't overlap. With the order off the gap shrinks to
  about 1 ms, and on DuckDB `main` it is gone (§7.3). So it comes from the
  single-threaded path, not from preparing the statement. Why the uncached
  variant suffers more on that path is not explained.

### 7.3 The same benchmark on DuckDB `main`

The library is DuckDB `main` at `dcb7f0c7` (2026-12-29), reporting
`v2.1.0-dev1`, linked with `-d:duckdbLibDir` (§3.2). Build:

```sh
cmake -S duckdb-main -B duckdb-main/build/reldebug -G Ninja \
  -DCMAKE_BUILD_TYPE=RelWithDebInfo \
  -DCMAKE_C_FLAGS="-fno-omit-frame-pointer -mno-omit-leaf-frame-pointer" \
  -DCMAKE_CXX_FLAGS="-fno-omit-frame-pointer -mno-omit-leaf-frame-pointer" \
  -DBUILD_EXTENSIONS="core_functions;parquet;json;icu;tpch" \
  -DSTATICALLY_LINK_EXTENSIONS="core_functions;parquet;json;icu;tpch" \
  -DBUILD_SHELL=OFF -DBUILD_UNITTESTS=OFF -DENABLE_EXTENSION_AUTOINSTALL=OFF
systemd-run --user --scope -p MemoryMax=16G -p MemorySwapMax=0 \
  ninja -C duckdb-main/build/reldebug -j 6 duckdb
```

**Always cap the job count and memory.** This machine has 32 GB of RAM.
Ninja's default of nproc + 2 jobs (34 here), with debug info, ran it out of
memory, and the kernel killed desktop programs. `-j 6` with a 16 GB cgroup
limit finished without trouble; if the estimate is wrong, only the build is
killed. 2.x needs `STATICALLY_LINK_EXTENSIONS` for tpch to be linked
(`tools/cross/build_duckdb.sh` documents this). A dev build cannot download
extensions.

| Case | r1 | r2 | r3 | median ms | CPU ms | CPU / wall | 2.0.1 median | 2.0.1 CPU/wall |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| numeric, no args | 8.08 | 8.29 | 8.21 | 8.21 | 16.3 | 2.0 | 8.14 | 2.4 |
| numeric, args, cached | 8.22 | 8.48 | 8.11 | 8.22 | 16.8 | 2.0 | 15.19 | 1.0 |
| numeric, args, uncached | 8.35 | 8.91 | 8.60 | 8.60 | 18.7 | 2.2 | 15.78 | 1.1 |
| strings, no args | 100.33 | 100.51 | 100.34 | 100.34 | 124.2 | 1.2 | 97.10 | 1.2 |
| strings, args, cached | 99.72 | 100.43 | 100.54 | 100.43 | 122.6 | 1.2 | 113.39 | 1.0 |
| strings, args, uncached | 100.16 | 100.37 | 100.88 | 100.37 | 126.5 | 1.3 | 120.21 | 0.9 |

**Reading.**

- **On `main`, a query with arguments costs the same as one without.** The
  prepared cases are parallel again (CPU/wall 2.0–2.2). duckdb/duckdb#28761
  removed `PhysicalExecute`, so `GetSources()` reaches the table scan.
- **Three routes give the same answer:** the 2.0.1 source (§7.1), insertion
  order off on 2.0.1 (§7.1), and `main` with the cause removed.
- **Compare only within one library.** This `-O2` `RelWithDebInfo` build is
  not comparable in absolute time with Arch's `-O3` LTO 2.0.1. For example,
  strings without arguments take 100.3 ms here against 97.1 ms there.
- **More DuckDB threads barely help the string cases.** CPU/wall is 1.2 on
  both libraries, because most of their time is NimDrake decoding strings on
  the main thread. Amdahl's law: "the speedup of a parallel program is limited
  by its serial part" (Bakhvalov pp. 287–288, Figure 13.1). That serial part
  is the next target.

## 8. Not covered yet

These recipes exist but have not been re-checked for this guide:

- `just benchmark-heaptrack <file> <case> [iterations]` (allocation profile of
  one scenario case)
- `just samply <file>` (sampling profile in the Firefox profiler format)

## 9. Reading list

- Bakhvalov §2.1 "Noise in Modern Systems", p. 24
- Bakhvalov §2.6 "Microbenchmarks", p. 34
- Bakhvalov §2.7 "Active Benchmarking", p. 35
- Bakhvalov §5.4.3 "Collecting Call Stacks", p. 114
- Bakhvalov §7.4 "Linux Perf", p. 168, and §7.5 "Flame Graphs", p. 169
- Bakhvalov §4.2 "CPU Utilization", p. 78; §13.1 "Parallel Efficiency Metrics", p. 287; Amdahl's law, pp. 287–288 (Figure 13.1)
- Bakhvalov §8.2 "Dynamic Memory Allocation", p. 198
- Fabian §9.10 "Don't get evicted", p. 187, and §16.6 "Hot, cold, access", p. 295
