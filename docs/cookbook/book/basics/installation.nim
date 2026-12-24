import nimib, nimibook
import ../cookbook_theme
import nimdrake

nbInit(theme = useCookbook)

nbText: """
# Installation

Install NimDrake, make the native DuckDB library available, and run a first
query. NimDrake requires Nim 2.2.6 or later.

## Install the package

NimDrake is not in the Nimble package list yet, so install it from its address:

```bash
nimble install https://github.com/BontaVlad/NimDrake
```

In a project, add `requires "https://github.com/BontaVlad/NimDrake"` to your `.nimble`
file instead.

The install task downloads the supported DuckDB release for your platform and
checks it with a fixed SHA-256 digest before extraction. It supports Linux
(amd64, arm64), macOS (universal), and Windows (amd64, arm64).

NimDrake stores the library and `duckdb.h` in the `include` directory of the installed package.
The FFI module adds that directory to the linker and runtime search paths.
"""

nbText: """
## Use a system DuckDB library

You can use a system DuckDB instead of the downloaded library. The build
looks for it through `pkg-config` and standard platform library locations.

The C header and the native library must come from compatible DuckDB
releases. An old library can link but lack a symbol that the wrapper uses.

In a NimDrake source checkout, download the pinned library with:

```bash
just fetch-lib
```

This installs DuckDB 1.5.4. The same bindings also work with DuckDB 2.0.1; set
`DUCKDB_VERSION` to download it instead:

```bash
DUCKDB_VERSION=2.0.1 just fetch-lib
```

DuckDB 1.x cannot open database files created by DuckDB 2.x. DuckDB 2.x can
read and write files created by 1.x.

Do not copy any other `libduckdb` into `src/include`. The checked-in C
bindings are tested with these two versions only.
"""

nbText: """
## Run a smoke query

A connection keeps its database alive, so this one-liner is enough. Keep the
`Database` in a variable when you want more than one connection.
"""

nbCodeInBlock:
  let db = newDatabase()
  let con = db.connect()

  let result = con.execute("""
    SELECT i, i * i AS square
    FROM range(1, 6) AS t(i)
    ORDER BY i
  """)
  echo result

nbText: """
Compile and run your program with the usual Nim command:

```bash
nim c -r app.nim
```

A successful query confirms four things: Nim finds the package, the linker
finds DuckDB, the loader opens it at run time, and the wrapper can execute
SQL.
"""

nbText: """
## Install optional features

Each optional feature needs one more package and one define. For Arrow, add this
to your `.nimble` file:

```nim
requires "https://github.com/BontaVlad/NimDrake", "narrow >= 0.1.0"
```

and this to a `config.nims` next to it:

```nim
switch("define", "features.nimdrake.arrow")
```

For Arraymancer, use `"arraymancer >= 0.7.33"` and `features.nimdrake.tensor`.

The `arrow` feature also needs `arrow-glib`, `arrow-dataset-glib`, and
`parquet-glib`, all found by `pkg-config`. The `tensor` feature adds
`registerTensor`.

Enable only the features you use. Each one adds compile-time and native
dependencies.
"""

nbText: """
## Build the cookbook and tests

To work on NimDrake itself, clone the repository and run in it:

```bash
nimble install --depsOnly
just fetch-lib
just test
just cookbook
```

The cookbook build compiles and runs every example. Rendering the HTML is not
enough, because the code output is part of the book.
"""

nbSave
