import std/[cmdline, strutils, parseutils, os]

# --- Project paths ---
switch("path", thisDir() / "src")
# unittest2's collect mode (-d:unittest2Compat=false) runs the tests from an
# atexit handler, which on the C backend cannot change the exit status:
# failing tests exited 0, so neither `just test` nor CI could fail on them.
# Compat mode (the default) runs tests inline and exits 1 on failure.

# --- Thread safety ---
# thread-safe Database sharing requires threading/smartptrs which needs
# --threads:on; make it explicit so the requirement is visible.
switch("threads", "on")

# --- Cross-compilation target (-d:nimdrakeTarget=<name>) ---
# `nim c -d:nimdrakeTarget=linux-armv7 file.nim` builds for a target listed in
# tools/cross/targets.txt: it sets --os/--cpu, uses zig (tools/cross/zigcc) as
# C compiler and linker with the target's -target/-mcpu, and links the DuckDB
# library vendored under src/include/<target>/ by
# `just build-duckdb <version> <target>`. src/ffi.nim reads the same define
# and adds the -L/-l/rpath flags, so an installed package links the same way;
# config.nims and tools/cross are not installed, though, so there the
# --os/--cpu/compiler flags have to come from the user's own build.
#
# -d:duckdbLibDir=<dir> links the libduckdb in <dir> instead (also in ffi.nim).
const nimdrakeTarget {.strdefine.} = ""
const duckdbLibDir {.strdefine.} = ""

var crossCPU = ""
if nimdrakeTarget.len > 0:
  for line in readFile(thisDir() / "tools" / "cross" / "targets.txt").splitLines:
    let col = line.splitWhitespace
    if col.len >= 6 and col[0] == nimdrakeTarget:
      crossCPU = col[2]
      switch("os", col[1])
      switch("cpu", col[2])
      switch("cc", "clang")
      let zigcc = thisDir() / "tools" / "cross" / "zigcc"
      switch("clang.exe", zigcc)
      switch("clang.linkerexe", zigcc)
      let targetFlags = "-target " & col[3] & " -mcpu=" & col[4]
      switch("passC", targetFlags)
      switch("passL", targetFlags)
  if crossCPU.len == 0:
    echo "Fatal: unknown -d:nimdrakeTarget=", nimdrakeTarget,
      " (targets are listed in tools/cross/targets.txt)"
    quit(1)

# --- DuckDB link resolution (safe for LSP) ---
# nimsuggest evaluates config.nims on every keystroke; guard shell calls so
# the language server doesn't hang on `gorge("pkg-config ...")`.
#
# Arrow GLib (features.nimdrake.arrow) needs nothing here: narrow >= 0.1.0
# finds it with pkg-config, checks the version and adds the link flags itself.
#
# Lookup order (skipped entirely during futhark binding generation — it only
# parses headers, no linking):
#   1. Local:  src/include/libduckdb.{so|dylib|dll}  (vendored via `just fetch-lib`)
#   2. System: pkg-config --exists duckdb, else ldconfig -p grep
#   3. Error:  fail fast with a clear message
when not defined(nimsuggest) and not defined(useFuthark):
  const duckdbIncDir = thisDir() / "src" / "include"

  proc duckdbLocalLib(): string =
    when defined(macosx):  result = duckdbIncDir / "libduckdb.dylib"
    elif defined(windows): result = duckdbIncDir / "duckdb.dll"
    else:                  result = duckdbIncDir / "libduckdb.so"

  if nimdrakeTarget.len > 0 or duckdbLibDir.len > 0:
    # Tier 0: explicit library location (cross target or -d:duckdbLibDir).
    # ffi.nim adds the link flags; only check the library is there, so a
    # missing build fails with a hint instead of a linker error. Never probe
    # the host: its ldconfig/pkg-config describe the wrong machine.
    let libDir =
      if duckdbLibDir.len > 0: duckdbLibDir
      else: duckdbIncDir / nimdrakeTarget
    if not (fileExists(libDir / "libduckdb.so") or
            fileExists(libDir / "libduckdb.dylib") or
            fileExists(libDir / "duckdb.dll")):
      echo "Fatal: no libduckdb in ", libDir
      if duckdbLibDir.len == 0:
        echo "  build it with `just build-duckdb <version> ", nimdrakeTarget, "`"
      quit(1)
  elif fileExists(duckdbLocalLib()):
    # Tier 1: vendored lib under src/include/.
    # -L finds it at link time; -Wl,-rpath,<abs dir> lets the runtime loader
    # find it without LD_LIBRARY_PATH or /etc/ld.so.conf.d edits.
    switch("passL", "-L" & duckdbIncDir)
    switch("passL", "-lduckdb")
    switch("passL", "-Wl,-rpath," & duckdbIncDir)
    when defined(linux):
      switch("passL", "-Wl,-rpath,\\$ORIGIN/include")
      switch("passL", "-Wl,-rpath,\\$ORIGIN/src/include")
    when defined(macosx):
      # Keep the system path as a secondary rpath so a missing vendored dylib
      # doesn't shadow a system install users may have for other tools.
      switch("passL", "-Wl,-rpath,/usr/local/lib")
    when defined(windows):
      switch("passC", "-Wno-implicit-function-declaration")
  else:
    # Tier 2: probe for a system-installed libduckdb.
    # pkg-config is the preferred signal (vcpkg/Conan/Homebrew ship .pc files).
    # The fallback is platform-specific:
    #   Linux:  ldconfig -p (covers distro installs without a .pc file)
    #   macOS:  check standard dylib paths (ldconfig doesn't exist on macOS)
    #   Windows: check MSYS2/mingw default lib dir for the import library
    let pcOk = gorge("pkg-config --exists duckdb && echo yes || echo no").strip == "yes"
    var sysOk = false
    when defined(macosx):
      sysOk = fileExists("/usr/local/lib/libduckdb.dylib") or
              fileExists("/opt/homebrew/lib/libduckdb.dylib")
    elif defined(linux):
      sysOk = gorge("ldconfig -p 2>/dev/null | grep -qi libduckdb && echo yes || echo no").strip == "yes"
    elif defined(windows):
      # MSYS2 root is not fixed: setup-msys2 extracts to a versioned
      # hostedtoolcache dir. CI exports MINGW_PREFIX_WIN (e.g. C:/.../mingw64);
      # fall back to the conventional C:/msys64 for local installs.
      let mingwLib = getEnv("MINGW_PREFIX_WIN") / "lib"
      sysOk = fileExists(mingwLib / "libduckdb.lib") or
              fileExists(mingwLib / "duckdb.lib")
    if pcOk or sysOk:
      when defined(windows):
        switch("passL", "-L" & getEnv("MINGW_PREFIX_WIN", "C:/msys64/mingw64") / "lib")
      switch("passL", "-lduckdb")
      when defined(macosx):
        switch("passL", "-Wl,-rpath,/usr/local/lib")
      when defined(windows):
        switch("passC", "-Wno-implicit-function-declaration")
    else:
      # Tier 3: nothing found. Fail the build with an actionable message.
      echo "Fatal: libduckdb not found. Either:"
      echo "  (1) run `just fetch-lib` to vendor libduckdb.so + duckdb.h under src/include/, or"
      echo "  (2) install libduckdb system-wide (and ensure a pkg-config .pc file or a standard library path entry)."
      quit(1)

# --- Sanitizers (opt-in via -d:useSanitizers) ---
when defined(useSanitizers):
  switch("passL", "-fsanitize=address")
  switch("passC", "-fsanitize=address")
  switch("passL", "-lasan")
  switch("define", "useMalloc")
  switch("stacktrace", "on")
  switch("excessiveStackTrace", "on")
  switch("debuginfo", "on")

# --- Cross-compilation / Int128 support ---
# hostCPU already reflects --cpu, in both the --cpu:x and --cpu=x forms;
# -d:nimdrakeTarget switches the CPU from this script, so take that one from
# the target table. buildCPU is the machine running the compiler.
let targetCPU = if crossCPU.len > 0: crossCPU else: hostCPU
var isInt128Supported = true
var isStaticBuild = false

for param in commandLineParams():
  if param == "--passL:-static":
    isStaticBuild = true

if targetCPU != buildCPU:
  echo "Cross-compiling for CPU: ", targetCPU
  case targetCPU
  of "amd64", "x86_64", "powerpc64", "powerpc64el":
    isInt128Supported = true
  of "i386", "arm", "arm64", "aarch64", "riscv64":
    isInt128Supported = false
  else:
    echo "Warning: Unknown target CPU. Assuming no Int128 support."
    isInt128Supported = false

# echo "Target CPU: ", targetCPU
# echo "Int128 support: ", isInt128Supported

if isInt128Supported:
  switch(
    "define",
    "useCInt128=cunotequal,cnotequal,cuequal,cequal,cugreaterthanorequal,cgreaterthanorequal,cugreaterthan,cgreaterthan,culessthan,clessthan,culessthanorequal,clessthanorequal,cubitand,cbitand,cubitor,cbitor,cubitnot,cbitnot,cubitxor,cbitxor,cushl,cshl,cushr,cshr,cuplus,cplus,cuminus,cminus,cuminusunary,cminusunary,cumul64by64To128,cumul,cmul,cudivmod,cdivmod,cudiv,cdiv,cumod,cmod",
  )
else:
  echo "Int128 features disabled for target CPU: ", targetCPU
  switch("define", "noInt128Support")

if isStaticBuild:
  echo "Static build detected: skipping rpath/sanitizers"

# --- Warnings as errors ---
# Every warning in our own modules is an error. The compiler hides warnings of
# installed packages, except messages a package prints on purpose (`User`), so
# that one stays a warning. Nim has no switch for all warnings at once.
# Projects that use NimDrake never read this file.
var fatal = @[
  "AboveMaxSizeSet", "AmbiguousLink", "BrokenLink", "CaseTransition",
  "CommentXIgnored", "CStringConv", "CycleCreated", "Deprecated", "Destructor",
  "DotLikeOps", "EachIdentIsTuple", "Effect", "EnumConv", "GcMem", "GcUnsafe2",
  "HoleEnumConv", "IgnoredSymbolInjection", "ImplicitDefaultValue",
  "ImplicitTemplateRedefinition", "IndexCheck", "InheritFromException",
  "LanguageXNotSupported", "OctalEscape", "ProveInit", "PtrToCstringConv",
  "RedefinitionOfLabel", "ResultShadowed", "Spacing", "StmtListLambda",
  "StrictNotNil", "TypelessParam", "Uninit", "UnknownMagic",
  "UnknownSubstitutionX", "UnnamedBreak", "UnreachableCode", "UnreachableElse",
  "UnsafeCode", "UnsafeDefault", "UnsafeSetLen", "UnusedImport",
  "UnusedImportdoc", "UseBase"]
when (NimMajor, NimMinor) >= (2, 4):
  # Off by default: import cycles without {.cyclic.} are deprecated.
  switch("warning", "ImplicitCyclicImport:on")
  fatal.add ["ImplicitCyclicImport", "InvalidCmpOp", "LargeStackObject",
    "LongLiterals", "NotCmp", "TupleTypePragma", "UnreachableExcept"]
for name in fatal:
  switch("warningAsError", name & ":on")

# --- Nimble integration ---
# begin Nimble config (version 2)
when withDir(thisDir(), system.fileExists("nimble.paths")):
  include "nimble.paths"
# end Nimble config

# Cross-compilation (see "Cross-compilation target" above):
#   just build-duckdb 2.0.1 linux-armv7          # once per DuckDB version
#   nim c -d:nimdrakeTarget=linux-armv7 app.nim  # binary + rpath $ORIGIN
#   just cross-test linux-armv7 user@board       # run the suite on a board
