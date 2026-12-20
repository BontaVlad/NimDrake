import nimib, nimibook
import ../cookbook_theme
import nimdrake
import std/[options, strutils]

nbInit(theme = useCookbook)

nbText: """
# User-Defined Functions

NimDrake can register your Nim procs as DuckDB scalar, aggregate, and table
functions, so SQL queries can call back into Nim. Use this when the logic is
easier to write in Nim than in SQL, or when it needs to reach into your
application.
"""

nbText: """
## Write a scalar function

Register a plain Nim proc with `registerScalar`. Its parameter and return
types become the SQL function signature. SQL integer literals are `INTEGER`,
so cast them to `BIGINT` when your proc takes `int64`.
"""

nbCodeInBlock:
  proc multiply(a, b: int64): int64 = a * b

  let con = newDatabase().connect()
  con.registerScalar(multiply)

  echo con.execute("SELECT multiply(3::BIGINT, 7::BIGINT) AS result")

nbText: """
## Write a scalar inline under a SQL name

For one-off logic, pass a lambda and choose the SQL name. A lambda works the
same way as a named proc, including NULL propagation and `Option` handling.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  con.registerScalar("tax", proc(price: float64): float64 = price * 1.2)

  echo con.execute("""
    SELECT tax(100.0) AS with_tax, tax(15.0) AS small_tax
  """)

nbText: """
A named proc can also be registered under a different SQL name:
`con.registerScalar("tax", priceWithTax)`. The Nim proc keeps its own name for
direct calls.
"""

nbText: """
## Work with strings and mixed types

Parameters and the return type can mix freely as long as each type maps to a
DuckDB type. If the proc raises, the query fails with `OperationError`.
"""

nbCodeInBlock:
  proc shout(s: string): string = s.toUpperAscii & "!"
  proc repeatStr(s: string, n: int64): string = s.repeat(n.int)

  let con = newDatabase().connect()
  con.registerScalar(shout)
  con.registerScalar(repeatStr)

  echo con.execute("""
    SELECT
      shout('hello'::VARCHAR) AS loud,
      repeatStr('ab'::VARCHAR, 3::BIGINT) AS repeated
  """)

nbText: """
## Use a scalar function in a query

Call your function in the select list or in a `WHERE` clause, just like a
built-in SQL function.
"""

nbCodeInBlock:
  proc isHigh(value: float64): bool = value >= 10.0

  let con = newDatabase().connect()
  con.execute("CREATE TABLE reading (id INTEGER, value DOUBLE)")
  con.execute("INSERT INTO reading VALUES (1, 4.0), (2, 12.0), (3, 9.5), (4, 25.0)")
  con.registerScalar(isHigh)

  echo con.execute("""
    SELECT id, value
    FROM reading
    WHERE isHigh(value)
    ORDER BY id
  """)

nbText: """
## Handle NULL inputs

NULL propagates automatically: if any argument is NULL, NimDrake skips your
proc and writes NULL to the result.
"""

nbCodeInBlock:
  proc add(a, b: int64): int64 = a + b

  let con = newDatabase().connect()
  con.registerScalar(add)

  let r = con.execute("""
    SELECT add(NULL::BIGINT, 42::BIGINT) AS with_null, add(1::BIGINT, 2::BIGINT) AS ok
  """)
  for chunk in r:
    let withNull = chunk.vector(0).bindAs DuckType.BigInt
    let ok = chunk.vector(1).bindAs DuckType.BigInt
    echo "first result is NULL: ", not withNull.valid(0)
    echo "second result: ", ok[0]

nbText: """
## Handle NULL yourself with Option

Use an `Option[T]` parameter to receive NULL instead of having the proc skipped,
and an `Option[T]` return type to produce NULL for some inputs. Plain parameters
still propagate NULL: if one of them is NULL, the proc is not called.
"""

nbCodeInBlock:
  proc label(s: Option[string]): string =
    if s.isSome: s.get else: "missing"

  proc safeDiv(a, b: int64): Option[float64] =
    if b == 0: none(float64) else: some(a.float64 / b.float64)

  let con = newDatabase().connect()
  con.registerScalar(label)
  con.registerScalar(safeDiv)

  echo con.execute("""
    SELECT
      label(NULL::VARCHAR) AS missing_label,
      safeDiv(10::BIGINT, 2::BIGINT) AS quotient,
      safeDiv(10::BIGINT, 0::BIGINT) AS div_by_zero
  """)

nbText: """
## Build an aggregate from a state type

An aggregate is four small procs over a state object. Define the procs with the
conventional names `init`, `update`, `combine`, and `finalize` for your state
type, then pass the state type to `registerAggregate`. The overload whose first
parameter matches the state type is selected, so several state types can use
the same four names in one module.
"""

nbCode:
  type MeanState = object
    total: float64
    count: int64

  proc init(s: var MeanState) =
    s.total = 0
    s.count = 0

  proc update(s: var MeanState, val: int64) =
    s.total += val.float64
    inc s.count

  proc combine(dest: var MeanState, src: MeanState) =
    dest.total += src.total
    dest.count += src.count

  proc finalize(s: MeanState): float64 =
    if s.count == 0: 0.0 else: s.total / s.count.float64

nbCodeInBlock:
  let con = newDatabase().connect()
  con.registerAggregate("my_avg", MeanState)

  echo con.execute("""
    SELECT (i % 2)::INTEGER AS group_id, my_avg(i) AS average
    FROM range(1, 5) t(i)
    GROUP BY group_id
    ORDER BY group_id
  """)

nbText: """
## Write an aggregate function with explicit procs (full control)

Passing the four procs explicitly is the full-control variant: use it when the
callbacks have other names, or when you need an optional `destroy` proc.
`init` sets the initial state, `update` folds in one value, `combine` merges
two states, and `finalize` produces the result.
"""

nbCode:
  type SumState = object
    total: int64

  proc sumInit(s: var SumState) = s.total = 0
  proc sumUpdate(s: var SumState, val: int64) = s.total += val
  proc sumCombine(dest: var SumState, src: SumState) = dest.total += src.total
  proc sumFinalize(s: SumState): int64 = s.total

nbCodeInBlock:
  let con = newDatabase().connect()
  con.registerAggregate("my_sum", sumInit, sumUpdate, sumCombine, sumFinalize)

  echo con.execute("SELECT my_sum(i) AS total FROM range(1, 101) t(i)")

nbText: """
## Use an aggregate with GROUP BY

The same aggregate works with `GROUP BY`. DuckDB calls `combine` when it
merges partial states from different threads or groups. NULL inputs are
skipped before `update` runs, as in standard SQL.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  con.registerAggregate("my_sum", sumInit, sumUpdate, sumCombine, sumFinalize)

  echo con.execute("""
    SELECT (i % 3)::INTEGER AS group_id, my_sum(i) AS total
    FROM range(0, 9) t(i)
    GROUP BY group_id
    ORDER BY group_id
  """)

nbText: """
## Track several values in the aggregate state

The state can be any Nim object. An average needs a total and a count;
`finalize` can return a different type from the inputs.
"""

nbCodeInBlock:
  type AvgState = object
    total: float64
    count: int64

  proc avgInit(s: var AvgState) =
    s.total = 0
    s.count = 0

  proc avgUpdate(s: var AvgState, val: int64) =
    s.total += val.float64
    inc s.count

  proc avgCombine(dest: var AvgState, src: AvgState) =
    dest.total += src.total
    dest.count += src.count

  proc avgFinalize(s: AvgState): float64 =
    if s.count == 0: 0.0 else: s.total / s.count.float64

  let con = newDatabase().connect()
  con.registerAggregate("my_avg", avgInit, avgUpdate, avgCombine, avgFinalize)

  echo con.execute("SELECT my_avg(i) AS average FROM range(1, 11) t(i)")

nbText: """
## Turn an iterator into a table function

A `{.closure.}` iterator becomes a table function. Its parameters are the SQL
arguments. A named tuple return type gives one column per field; a plain type
gives a single column.
"""

nbCodeInBlock:
  iterator fibonacci(n: int): tuple[idx: int, fib: int] {.closure.} =
    var a = 0
    var b = 1
    for idx in 0 ..< n:
      yield (idx: idx, fib: a)
      let next = a + b
      a = b
      b = next

  let con = newDatabase().connect()
  con.registerTableFunction(fibonacci)

  echo con.execute("SELECT * FROM fibonacci(8) ORDER BY idx")

nbText: """
## Return a single column with parameters

An iterator that yields a plain type produces one column named after the
function. Each iterator parameter becomes a SQL argument.
"""

nbCodeInBlock:
  iterator rangeStep(start, stop, step: int): int {.closure.} =
    var i = start
    while i < stop:
      yield i
      i += step

  let con = newDatabase().connect()
  con.registerTableFunction(rangeStep)

  echo con.execute("SELECT * FROM rangeStep(0, 12, 4)")

nbText: """
## Pass strings to a table function

String parameters work too. To produce NULL cells, yield `Option[T]`; to
receive SQL NULL as an argument, take an `Option[T]` parameter.
"""

nbCodeInBlock:
  iterator suffix(count: int, tag: string): string {.closure.} =
    for i in 0 ..< count:
      yield tag & "_" & $i

  let con = newDatabase().connect()
  con.registerTableFunction(suffix)

  echo con.execute("""
    SELECT value
    FROM suffix(3, 'evt') AS t(value)
    ORDER BY value
  """)

nbText: """
## Keep callbacks thread-safe

DuckDB may call scalar, aggregate, and table functions on its worker threads,
and several calls can run at once. Do not mutate shared Nim state without a
lock, and do not rely on thread-local application state. On Nim 2.4, NimDrake
registers DuckDB worker threads with Nim's allocator before entering a
callback, so allocating inside a callback is safe. Registration lives on the
connection, so register the functions on every connection that will call them.
"""

nbSave
