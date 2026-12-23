# Package

import std/[os, strutils]

version       = "0.1.0"
author        = "Sergiu Vlad Bonta"
description   = "Duckdb nim wrapper"
license       = "MIT"
srcDir        = "src"
bin           = @["nimdrake"]

# Dependencies - normal/prod
# Required by code under src/ at build/runtime.

requires "nim >= 2.0.0", "nint128", "decimal >= 0.0.2",
         "terminaltables >= 0.1.1", "uuid4 >= 0.9.3", "fusion >= 1.2",
         "threading >= 0.2.1"

# Optional features
# Activate with: nimble install --parser:declarative --features:arrow
# Code gates on `when defined(features.nimdrake.arrow)`.
# narrow wraps the Apache Arrow GLib C API. It needs the system libraries
# arrow-glib, arrow-dataset-glib and parquet-glib (Arrow GLib 24 or newer),
# found through pkg-config; narrow adds the compiler and linker flags itself.
# See https://github.com/BontaVlad/narrow for details.

feature "arrow":
  requires "narrow >= 0.1.0"

feature "tensor":
  requires "arraymancer"

# Dependencies - dev
# Only used by tests, benchmarks, or wrapper regeneration (-d:useFuthark).
# Activate with: nimble install --parser:declarative --features:dev
# Code can gate on `when defined(features.nimdrake.dev)`.

dev:
  requires "criterion >= 0.3.1", "unittest2 >= 0.2.3",
           "nimibook >= 0.4.0"

# Tasks

# DUCKDB_VERSION selects the release to fetch; 1.5.4 stays the default.
const supportedDuckdbVersions = ["1.5.4", "2.0.1"]

proc fetchLib() =
  let requestedVersion = getEnv("DUCKDB_VERSION")
  let version =
    if requestedVersion.len == 0: "1.5.4"
    else: requestedVersion
  if version notin supportedDuckdbVersions:
    echo "Unsupported DUCKDB_VERSION: ", version,
      ". Supported versions: ", supportedDuckdbVersions.join(", ")
    quit(1)

  let includeDir = "src" / "include"
  mkDir(includeDir)

  var platform = ""
  var libraryName = ""

  when defined(linux):
    libraryName = "libduckdb.so"
    if hostCPU == "amd64":
      platform = "linux-amd64"
    elif hostCPU == "arm64":
      platform = "linux-arm64"
    else:
      echo "DuckDB automatic download does not support Linux CPU: ", hostCPU
      quit(1)
  elif defined(macosx):
    platform = "osx-universal"
    libraryName = "libduckdb.dylib"
  elif defined(windows):
    libraryName = "duckdb.dll"
    if hostCPU == "amd64":
      platform = "windows-amd64"
    elif hostCPU == "arm64":
      platform = "windows-arm64"
    else:
      echo "DuckDB automatic download does not support Windows CPU: ", hostCPU
      quit(1)
  else:
    echo "DuckDB automatic download does not support OS: ", hostOS
    quit(1)

  let asset =
    if version == "1.5.4": "libduckdb-" & platform & ".zip"
    else: "duckdb-shared-libs-" & platform & ".tar.gz"
  let expectedSha256 =
    if version == "1.5.4":
      case platform
      of "linux-amd64":
        "838d98a85e697bab9935010c88a8c67d3312ccedcab4cb4a0ba01da65113bb70"
      of "linux-arm64":
        "7e154fd14d5b7afd7c9f36071000bf4badd3fa57a125cf7dc596f2c5ad82c1b2"
      of "osx-universal":
        "3f3c52970ad1407ec5037062e1a5e575b24bd5b993c889f89fe5876eff47782c"
      of "windows-amd64":
        "74e73afd3b010c6f310e14a961fff679f876952bc196f82584b0e2e76d11a91f"
      of "windows-arm64":
        "8056a9fc58a7c0ced9ebd5eb804e1bd2caf0e1ffb6711c8bd0c3ac0558a7da7f"
      else: ""
    else:
      case platform
      of "linux-amd64":
        "e25502612fed533a243b61f23a2a574daad030e7e88906222a5f0ab30d06769e"
      of "linux-arm64":
        "811e8b4d0226f5e531f583aadc798070ffb33b350e3823be563a2ebeb2c68593"
      of "osx-universal":
        "9a4be5a2a31ad5bb8c92bf37f18d59b9c10a79b392d7848cabd6eb2e05837449"
      of "windows-amd64":
        "d51f23831423b82418ee1d5bae324484f9fbe4a2c2424fa5b6be3392453c62ce"
      of "windows-arm64":
        "8b5a2b23f78f96bcf8b22204629f02f6b49e08383717338c6b5f951874d1f09e"
      else: ""

  let libraryPath = includeDir / libraryName
  let headerPath = includeDir / "duckdb.h"
  let importPath = includeDir / "libduckdb.lib"
  let versionPath = includeDir / "duckdb.version"
  if fileExists(libraryPath) and fileExists(headerPath) and
      (not defined(windows) or fileExists(importPath)):
    if requestedVersion.len == 0:
      return
    if fileExists(versionPath) and readFile(versionPath).strip() == version:
      return

  let tempDir = getTempDir() / "nimdrake-duckdb"
  let archivePath = tempDir / asset
  let extractDir = tempDir / "extract"
  let url = "https://github.com/duckdb/duckdb/releases/download/v" &
    version & "/" & asset

  try:
    rmDir(tempDir)
    mkDir(extractDir)
    exec "curl -fL --retry 3 --retry-all-errors --retry-delay 2 -o " &
      quoteShell(archivePath) & " " & quoteShell(url)

    if version == "1.5.4":
      when defined(windows):
        let psScript = "Expand-Archive -LiteralPath '" &
          archivePath.replace("'", "''") & "' -DestinationPath '" &
          extractDir.replace("'", "''") & "' -Force"
        exec "powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass " &
          "-Command " & quoteShell(psScript)
      else:
        try:
          exec "unzip -q -o " & quoteShell(archivePath) & " -d " &
            quoteShell(extractDir)
        except OSError:
          exec "bsdtar -xf " & quoteShell(archivePath) & " -C " &
            quoteShell(extractDir)
    else:
      exec "tar -xzf " & quoteShell(archivePath) & " -C " &
        quoteShell(extractDir)

    let digestCommand =
      when defined(windows):
        let psScript = "(Get-FileHash -Algorithm SHA256 -LiteralPath '" &
          archivePath.replace("'", "''") & "').Hash"
        "powershell -NoProfile -NonInteractive -Command " &
          quoteShell(psScript)
      else:
        "sha256sum " & quoteShell(archivePath) &
          " 2>/dev/null || shasum -a 256 " & quoteShell(archivePath)
    let (digestOutput, digestCode) = gorgeEx(digestCommand)
    if digestCode != 0 or digestOutput.splitWhitespace().len == 0 or
        digestOutput.splitWhitespace()[0].toLowerAscii != expectedSha256:
      echo "DuckDB archive checksum verification failed for ", asset
      quit(1)

    when defined(windows):
      exec "copy /Y " & quoteShell(extractDir / libraryName) & " " &
        quoteShell(libraryPath)
      exec "copy /Y " & quoteShell(extractDir / "duckdb.h") & " " &
        quoteShell(headerPath)
      exec "copy /Y " & quoteShell(extractDir / "duckdb.lib") & " " &
        quoteShell(importPath)
    else:
      exec "cp " & quoteShell(extractDir / libraryName) & " " &
        quoteShell(libraryPath)
      exec "cp " & quoteShell(extractDir / "duckdb.h") & " " &
        quoteShell(headerPath)
    writeFile(versionPath, version)
  finally:
    rmDir(tempDir)

task fetchLib, "Download the DuckDB native library for this platform":
  fetchLib()

before install:
  fetchLib()

when defined(windows):
  after install:
    # Nimble's global install puts the generated binary beside this file.
    # Keep the DLL beside it so Windows can resolve the runtime dependency.
    let installedDll =
      if fileExists("include/duckdb.dll"): "include/duckdb.dll"
      elif fileExists("src/include/duckdb.dll"): "src/include/duckdb.dll"
      else: ""
    if installedDll.len > 0:
      exec "copy /Y " & quoteShell(installedDll) & " " &
        quoteShell("duckdb.dll")

task test, "run testament":
  exec "testament p \"./tests/**/test_*.nim\""
  exec "find tests/ -type f ! -name \"*.*\" -delete 2> /dev/null"

task docs, "Generate documentation":
  exec "nimble doc --useSystemNim --verbose --docCmd:--passL:-lduckdb --project --outdir:docs --git.url:https://github.com/BontaVlad/NimDrake --git.commit:main src/nimdrake.nim"

task generate, "Generate bindings":
  # Futhark is required only for binding generation, not for normal use
  exec "nimble install -y futhark"
  exec "nim c --maxLoopIterationsVM=10000000000 -d:useFuthark -d:nodeclguards:true -d:exportall:true -r src/nimdrake.nim"
