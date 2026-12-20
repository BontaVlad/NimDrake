## DuckDB start-up configuration: tune options such as worker threads or
## memory limits at database creation time.
##
## Options can also be set later with the SQL `SET`/`PRAGMA` statements,
## read with `current_setting()`, and reset with `RESET` — but a `Config`
## applies **only** at `newDatabase` time, before the first connection.
## See `duckdb_settings()` for the option catalog.
import std/[strformat, tables]
import /[ffi, exceptions, arc]

arcResource(duckdbDestroyConfig):
  type
    Config* = object
      handle: duckdbConfig
    ConfigValues* = Table[string, string] ## Option name → value pairs.

proc setConfig*(config: Config, name: string, option: string) =
  ## Sets the option `name` to `option` on `config`. Call this before passing
  ## the Config to `newDatabase`.
  ##
  ## Raises `OperationError` right away when DuckDB rejects the value for a
  ## known option (e.g. `threads = "many"`), and for some session-only
  ## settings (such as `enable_progress_bar`) — set those with SQL `SET` on a
  ## connection instead. An unknown option name is *not* rejected here:
  ## `newDatabase` raises `OperationError` for it when the database opens.

  runnableExamples:
    let conf = newConfig()
    conf.setConfig("threads", "8")

  check(
    duckdbSetConfig(config.rawHandle, name.cstring, option.cstring),
    fmt"Cannot set configuration option '{name}' to '{option}': the value " &
      "is invalid, or the option can only be set with SQL SET on a connection",
  )

proc newConfig*(): Config =
  ## Creates an empty configuration; pass it to `newDatabase` to apply the
  ## options you then set with `setConfig`.

  runnableExamples:
    let conf = newConfig()

  result = Config()
  check(duckdbCreateConfig(result.handle.addr), "Failed to create config")

proc newConfig*(values: ConfigValues): Config =
  ## Creates a configuration pre-filled from the option `values` table by
  ## calling `setConfig` for each pair, so an invalid value for a known option
  ## raises `OperationError` here. Unknown option names are only rejected
  ## later, by `newDatabase` (see `setConfig`).

  runnableExamples:
    import std/tables

    let conf = newConfig({"threads": "3"}.toTable)

  result = newConfig()
  for key, value in values:
    result.setConfig(key, value)
