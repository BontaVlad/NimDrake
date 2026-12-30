## Harness for the scenario benchmarks (`benchmarks/scenarios/sc_*.nim`).
##
## Each case is timed with Criterion's `bench` (criterion/impl.nim:20), which
## warms up, then runs samples of growing iteration counts and fits a slope
## (ns per iteration). Sampling stops when the time budget is spent **and**
## `minSamples` samples exist (impl.nim:63), and sample k runs about k
## iterations (impl.nim:12-18), so `minSamples` decides the run time of slow
## cases. Two configs keep every case short:
##
##   fast  cases under 1 ms     warmup 0.2 s, budget 0.5 s, 20 samples
##   slow  cases of 1-100 ms    1 warmup iteration, budget 0.5 s, 8 samples
##                              (>= 36 iterations, 3.6 s at 100 ms)
##
## CPU time (all threads, `cpuTime`) and wall time are read around each case,
## so CPU/wall comes from the same run. Both include Criterion's
## `GC_fullCollect` between samples (impl.nim:44), which runs untimed.
##
## Command line:
##   (none)            run every case
##   --only <text>     run the cases whose name contains <text>
##   --cases a,b,c     run only these cases (exact names, comma-separated;
##                     an unknown name exits with an error)
##   --list            print the case names
##   --case <name> -n <N>   run one case N times without Criterion (profiling)
##   --out <file>      write the results as JSON (or $NIMDRAKE_BENCH_OUTPUT)
import std/[os, strutils, strformat, times, monotimes, json, math]
import criterion/[config, impl, statistics, blackbox]
export blackbox

type
  Speed* = enum
    fast, slow

  Case = object
    name: string
    speed: Speed
    body: proc() {.closure.}

var cases: seq[Case]

proc addCase*(name: string, speed: Speed, body: proc() {.closure.}) =
  ## Registers a case. Names must be unique.
  for c in cases:
    doAssert c.name != name, "duplicate case name: " & name
  cases.add Case(name: name, speed: speed, body: body)

proc configFor(speed: Speed): Config =
  result = newDefaultConfig()
  result.resamples = 1000
  result.verbose = false
  case speed
  of fast:
    result.warmupBudget = 0.2
    result.budget = 0.5
    result.minSamples = 20
  of slow:
    result.warmupBudget = 1e-9 # the warmup loop runs exactly once
    result.budget = 0.5
    result.minSamples = 8

proc fmtTime(ns: float): string =
  if ns < 1e3: &"{ns:.0f} ns"
  elif ns < 1e6: &"{ns / 1e3:.2f} us"
  elif ns < 1e9: &"{ns / 1e6:.2f} ms"
  else: &"{ns / 1e9:.2f} s"

proc runCases*() =
  var only, caseName, casesArg, outPath: string
  var iterations = 1
  var list = false
  outPath = getEnv("NIMDRAKE_BENCH_OUTPUT", "")
  let args = commandLineParams()
  var i = 0
  while i < args.len:
    case args[i]
    of "--only": inc i; only = args[i]
    of "--cases": inc i; casesArg = args[i]
    of "--case": inc i; caseName = args[i]
    of "-n": inc i; iterations = parseInt(args[i])
    of "--out": inc i; outPath = args[i]
    of "--list": list = true
    else: quit("unknown option: " & args[i])
    inc i

  if list:
    for c in cases: echo c.name
    quit(0)

  var wanted: seq[string]
  for raw in casesArg.split(','):
    if casesArg.len == 0: break
    let name = raw.strip
    if name.len == 0:
      quit("empty case name in --cases: " & casesArg)
    if name notin wanted:
      wanted.add name
  for name in wanted:
    var found = false
    for c in cases:
      if c.name == name:
        found = true
        break
    if not found:
      quit("unknown case in --cases: " & name)

  if caseName.len > 0:
    for c in cases:
      if c.name == caseName:
        for _ in 0 ..< iterations: c.body()
        quit(0)
    quit("unknown case: " & caseName)

  echo &"""{"case":<34} {"time/iter":>11} {"95% CI":>23} {"CI%":>5} {"CPU/wall":>8} {"iters":>6} {"case s":>6}"""
  var results = newJArray()
  let suiteStart = getMonoTime()
  for c in cases:
    if only.len > 0 and only notin c.name: continue
    if wanted.len > 0 and c.name notin wanted: continue
    let cpu0 = cpuTime()
    let wall0 = getMonoTime()
    let st = bench(configFor(c.speed), c.name, c.body)
    let wall = (getMonoTime() - wall0).inNanoseconds.float / 1e9
    let cpu = cpuTime() - cpu0
    let s = st.samplesEst.slope
    let ciPct = 100.0 * (s.upper - s.lower) / s.value
    let iters = sum(st.iterations)
    var warn = ""
    if c.speed == fast and s.value > 1e6: warn = "  ! fast case over 1 ms"
    if s.value > 100e6: warn = "  ! over 100 ms per iteration"
    let ci = fmtTime(s.lower) & " - " & fmtTime(s.upper)
    echo &"{c.name:<34} {fmtTime(s.value):>11} {ci:>23} {ciPct:>5.1f} {cpu / wall:>8.2f} {iters:>6} {wall:>6.1f}{warn}"
    results.add %*{
      "label": c.name, "speed": $c.speed,
      "slope_ns": s.value, "slope_lower_ns": s.lower, "slope_upper_ns": s.upper,
      "mean_ns": st.samplesEst.mean.value, "stddev_ns": st.samplesEst.stddev.value,
      "rsquare": st.samplesEst.rsquare.value,
      "iterations": iters, "samples": st.iterations.len,
      "cpu_s": cpu, "wall_s": wall}
  let total = (getMonoTime() - suiteStart).inNanoseconds.float / 1e9
  echo &"total {total:.1f} s"
  if outPath.len > 0:
    writeFile(outPath, results.pretty)
    echo "results: ", outPath
