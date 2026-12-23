## Lazy vs eager registration of a large Arrow RecordBatch as a DuckDB view.
##
## Usage: bench_arrow_scan [lazy|eager] [rows]
## Run each mode in its own process so `getrusage` peak RSS is per mode.

when not defined(features.nimdrake.arrow):
  {.error: "bench_arrow_scan.nim requires -d:features.nimdrake.arrow".}

when defined(features.nimdrake.arrow):
  import std/[monotimes, os, strformat, strutils, times]
  import narrow
  import ../src/[database, query, qresult, types, table_scan, narrow_table_scan]

  type
    Timeval = object
      tv_sec, tv_usec: clong
    Rusage {.importc: "struct rusage", header: "<sys/resource.h>".} = object
      ru_utime, ru_stime: Timeval
      ru_maxrss: clong
      ru_ixrss, ru_idrss, ru_isrss, ru_minflt, ru_majflt, ru_nswap: clong
      ru_inblock, ru_oublock, ru_msgsnd, ru_msgrcv: clong
      ru_nsignals, ru_nvcsw, ru_nivcsw: clong

  proc getrusage(who: cint, usage: ptr Rusage): cint
    {.importc, header: "<sys/resource.h>".}

  proc peakRssMb(): float =
    var ru: Rusage
    discard getrusage(0, addr ru)
    ru.ru_maxrss.float / 1024.0

  proc makeBatch(rows: int): RecordBatch =
    let schema = newSchema([
      newField[int64]("i"),
      newField[float64]("f"),
      newField[string]("s"),
    ])
    var ivals = newSeq[int64](rows)
    var fvals = newSeq[float64](rows)
    var svals = newSeq[string](rows)
    for r in 0 ..< rows:
      ivals[r] = r.int64
      fvals[r] = r.float64 * 0.5
      svals[r] = "row-" & $r & "-padding"
    newRecordBatch(schema,
      newArray[int64](ivals), newArray[float64](fvals), newArray[string](svals))

  proc msSince(start: MonoTime): float =
    (getMonoTime() - start).inNanoseconds.float / 1_000_000.0

  let params = commandLineParams()
  let mode = if params.len > 0: params[0] else: "lazy"
  let rows = if params.len > 1: parseInt(params[1]) else: 5_000_000

  let conn = newDatabase().connect()
  let batch = makeBatch(rows)
  let baselineRss = peakRssMb()

  let regStart = getMonoTime()
  case mode
  of "lazy":
    conn.register(newArrowSource(batch, conn), name = "bench")
  of "eager":
    conn.register(newMaterialized(batch, conn), name = "bench")
  else:
    quit("usage: bench_arrow_scan [lazy|eager] [rows]", 2)
  let regMs = msSince(regStart)
  let afterRegRss = peakRssMb()

  const scanQuery = "SELECT sum(i), sum(f), sum(length(s)) FROM bench"
  var bestScanMs = 1e18
  for trial in 0 ..< 3:
    let scanStart = getMonoTime()
    let r = conn.execute(scanQuery)
    var ok = r.len == 1
    for chunk in r:
      let si = chunk.bindAs(0, DuckType.HugeInt)
      let sf = chunk.bindAs(1, DuckType.Double)
      let ss = chunk.bindAs(2, DuckType.HugeInt)
      ok = ok and si.len == 1 and sf.len == 1 and ss.len == 1
    doAssert ok
    bestScanMs = min(bestScanMs, msSince(scanStart))

  echo fmt"mode={mode} rows={rows} baseline_rss_mb={baselineRss:.1f} " &
    fmt"after_registration_rss_mb={afterRegRss:.1f} peak_rss_mb={peakRssMb():.1f} " &
    fmt"registration_ms={regMs:.2f} scan_ms={bestScanMs:.2f}"
