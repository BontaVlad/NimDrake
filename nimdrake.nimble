# Package

import std/[os, strutils]

version       = "0.1.0"
author        = "Sergiu Vlad Bonta"
description   = "Duckdb nim wrapper"
license       = "MIT"
srcDir        = "src"

# Dependencies - normal/prod
# Required by code under src/ at build/runtime.

requires "nim >= 2.2.6 & < 3.0.0",
         "nint128 >= 0.3.3 & < 1.0.0",
         "decimal >= 0.0.4 & < 1.0.0",
         "terminaltables >= 0.1.1 & < 1.0.0",
         "uuid4 >= 0.9.3 & < 1.0.0",
         "fusion >= 1.2.0 & < 2.0.0",
         "threading >= 0.3.0 & < 1.0.0"

# Optional features
# Activate with: nimble install --parser:declarative --features:arrow
# Code gates on `when defined(features.nimdrake.arrow)`.
# narrow wraps the Apache Arrow GLib C API. It needs the system libraries
# arrow-glib, arrow-dataset-glib and parquet-glib (Arrow GLib 24 or newer),
# found through pkg-config; narrow adds the compiler and linker flags itself.
# See https://github.com/BontaVlad/narrow for details.

feature "arrow":
  requires "narrow >= 0.1.0 & < 1.0.0"

feature "tensor":
  requires "arraymancer >= 0.7.33 & < 1.0.0"

# Dependencies - dev
# Only used by tests, benchmarks, or wrapper regeneration (-d:useFuthark).
# Nimble installs them on its own when nimdrake is the root package, i.e. when
# run in a checkout (`nimble install` here), and never for packages that
# depend on nimdrake. It then also defines `features.nimdrake.dev`, so code
# can gate on `when defined(features.nimdrake.dev)`.

dev:
  requires "criterion >= 0.3.1 & < 1.0.0",
           "unittest2 >= 0.3.0 & < 1.0.0",
           "nimibook >= 0.4.0 & < 1.0.0"

# Tasks

# DUCKDB_VERSION selects the release to fetch; 1.5.6 stays the default.
const supportedDuckdbVersions = ["1.5.6", "2.0.1"]

proc fetchLib() =
  let requestedVersion = getEnv("DUCKDB_VERSION")
  let version =
    if requestedVersion.len == 0: "1.5.6"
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
    if version == "1.5.6": "libduckdb-" & platform & ".zip"
    else: "duckdb-shared-libs-" & platform & ".tar.gz"
  let expectedSha256 =
    if version == "1.5.6":
      case platform
      of "linux-amd64":
        "b845005f5132a7d8180057c35e14a7626632258782f871a90861b19c1c03841b"
      of "linux-arm64":
        "b72ed9f05003f5e9d2015f7ceada6416b377d9dd33169cdde3c9e33897856eee"
      of "osx-universal":
        "e0bc007d9b0094c0970ac1847a8601d10aad07cbd2910ce586ec810f77b638d6"
      of "windows-amd64":
        "44cf59583f9951d2cb09b1bf115a63ecb2d8901e363903029d86c7d8683fe96a"
      of "windows-arm64":
        "c63285647e94c46d309b60d5dd1ff3cb2cdf9ca03e415a818ff7d8dbf838e0e8"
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

  # Next to the target, so every tool agrees on the path. An MSYS2 shell and
  # Windows itself disagree on where the temporary directory is.
  let downloadDir = getCurrentDir() / includeDir / "download"
  let archivePath = downloadDir / asset
  let url = "https://github.com/duckdb/duckdb/releases/download/v" &
    version & "/" & asset

  # No try/finally: the Nim script VM crashes when cleanup in a `finally` runs
  # after an exception, which hides the real error.
  proc run(command: string) =
    let (output, code) = gorgeEx(command)
    if code != 0:
      echo "Command failed (exit ", code, "): ", command
      echo output
      rmDir(downloadDir)
      quit(1)

  rmDir(downloadDir)
  mkDir(downloadDir)
  echo "Downloading ", url
  run "curl -fsSL --retry 3 --retry-all-errors --retry-delay 2 -o " &
    quoteShell(archivePath) & " " & quoteShell(url)

  let digestCommand =
    when defined(windows):
      "certutil -hashfile " & quoteShell(archivePath) & " SHA256"
    else:
      "sha256sum " & quoteShell(archivePath) &
        " 2>/dev/null || shasum -a 256 " & quoteShell(archivePath)
  let digestOutput = gorgeEx(digestCommand).output
  if expectedSha256 notin digestOutput.toLowerAscii:
    echo "DuckDB archive checksum verification failed for ", asset
    echo digestOutput
    rmDir(downloadDir)
    quit(1)

  when defined(windows):
    # Windows ships bsdtar, which also reads zip. Another tar on PATH (Git,
    # MSYS2) reads "C:" in a path as a host name.
    run quoteShell(getEnv("SystemRoot") / "System32" / "tar.exe") & " -xf " &
      quoteShell(archivePath) & " -C " & quoteShell(downloadDir)
  elif defined(macosx):
    run "tar -xf " & quoteShell(archivePath) & " -C " & quoteShell(downloadDir)
  else:
    if version == "1.5.6":
      run "unzip -q -o " & quoteShell(archivePath) & " -d " &
        quoteShell(downloadDir) & " || bsdtar -xf " & quoteShell(archivePath) &
        " -C " & quoteShell(downloadDir)
    else:
      run "tar -xzf " & quoteShell(archivePath) & " -C " &
        quoteShell(downloadDir)

  cpFile(downloadDir / libraryName, libraryPath)
  cpFile(downloadDir / "duckdb.h", headerPath)
  when defined(windows):
    cpFile(downloadDir / "duckdb.lib", importPath)
  writeFile(versionPath, version)
  rmDir(downloadDir)

task fetchLib, "Download the DuckDB native library for this platform":
  fetchLib()

before install:
  fetchLib()

task test, "run testament":
  exec "testament p \"./tests/**/test_*.nim\""
  exec "find tests/ -type f ! -name \"*.*\" -delete 2> /dev/null"

task docs, "Generate documentation":
  exec "nimble doc --useSystemNim --verbose --docCmd:--passL:-lduckdb --project --outdir:docs --git.url:https://github.com/BontaVlad/NimDrake --git.commit:main src/nimdrake.nim"

task generate, "Generate bindings":
  # Futhark is required only for binding generation, not for normal use
  exec "nimble install -y futhark"
  exec "nim c --maxLoopIterationsVM=10000000000 -d:useFuthark -d:nodeclguards:true -d:exportall:true -r src/nimdrake.nim"
