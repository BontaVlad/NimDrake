## Scenario benchmarks: fetching rows into Nim values. TPC-H SF0.1 in memory.
##
## Every NimDrake case `<x>_nim` has a floor `<x>_raw`: hand-written DuckDB C
## API code doing the same work and producing the same Nim values, with the
## same C calls NimDrake makes:
##   - no arguments: `duckdb_query` (what `con.all(T, sql)` calls,
##     src/query.nim:687-694);
##   - arguments: a statement prepared once (the statement cache) +
##     bind + `duckdb_execute_prepared` (src/query.nim:696-703, 733-746);
##   - uncached: prepare + bind + execute + destroy on every call.
## The floor reads strings and fixed-width values from the vectors directly.
## For DATE, TIMESTAMP, DECIMAL and UUID it calls the same per-value codec
## function as NimDrake (src/codec.nim: fromDatetime, fromTimestamp,
## fromDuckDecimal, fromDuckUuid), so `_nim - _raw` is the cost of NimDrake's
## fetch path, not of the value conversion. Non-optional columns are checked
## for NULL in both.
##
## Known: for DATE and TIMESTAMP the NimDrake case is 13-17% faster than the
## floor (round 1), although both call the same conversion (fromDuckDate /
## fromTimestamp, src/qresult.nim:958-967). The floor loses time elsewhere,
## likely in storing the DateTime; not yet profiled. Do not read
## `type_date` / `type_timestamp` as a NimDrake cost until that is explained.
##
## Each case has its own connection; settings are set once and asserted.
## Each timed body includes destroying its result. Point lookups rotate
## through every customer key.
##
## Cases:
##   all_page        100 customers by key range, no args
##   all_customer    all 15k customers, no args
##   all_lineitem    ~300k lineitems, 4 columns, no args
##   one             customer by key, `?`
##   value_count     count(*) of a customer's orders, `?`
##   value_name      c_name of a customer by key, `?`
##   bind_numbered   `$1`  (floor: one_raw)
##   bind_named      `$key` from a named tuple
##   bind_object     `$key` from an object
##   bind_option     `?` from Option[int64]
##   one_uncached    `?` with the statement cache off
##   type_<t>        one column of 150k rows per type
import std/[options, times, strutils]
import ../../src/nimdrake
import ../tpch_data
import ./harness

const
  CustomerCount = 15_000'i64
  PageSql = "SELECT * FROM customer WHERE c_custkey BETWEEN 1 AND 100 " &
    "ORDER BY c_custkey"
  CustomerSql = "SELECT * FROM customer"
  # About 300k of the 600k lineitems, to stay under 100 ms per iteration.
  LineitemSql = "SELECT l_orderkey, l_quantity, l_shipdate, l_shipmode " &
    "FROM lineitem WHERE l_orderkey <= 300000"
  OneSql = "SELECT * FROM customer WHERE c_custkey = ?"
  CountSql = "SELECT count(*) FROM orders WHERE o_custkey = ?"
  NameSql = "SELECT c_name FROM customer WHERE c_custkey = ?"
  # One column per type, 150k rows, derived from orders.
  TypedTableSql = """
    CREATE TABLE typed AS SELECT
      o_orderkey::BIGINT AS i64,
      o_custkey::INTEGER AS i32,
      o_totalprice::DOUBLE AS f64,
      (o_orderstatus = 'F') AS b,
      o_orderstatus AS s_short,
      o_comment AS s_long,
      o_orderdate AS d,
      o_orderdate::TIMESTAMP + to_seconds(o_orderkey % 86400) AS ts,
      o_totalprice AS dec,
      md5(o_comment)::UUID AS u,
      CASE WHEN o_orderkey % 3 = 0 THEN NULL ELSE o_clerk END AS opt_s
    FROM orders"""

type
  Customer = object
    custkey {.sqlName: "c_custkey".}: int64
    name {.sqlName: "c_name".}: string
    address {.sqlName: "c_address".}: string
    nationkey {.sqlName: "c_nationkey".}: int32
    phone {.sqlName: "c_phone".}: string
    acctbal {.sqlName: "c_acctbal", duckDecimal(15, 2).}: DecimalType
    mktsegment {.sqlName: "c_mktsegment".}: string
    comment {.sqlName: "c_comment".}: string

  Lineitem = object
    orderkey {.sqlName: "l_orderkey".}: int64
    quantity {.sqlName: "l_quantity", duckDecimal(15, 2).}: DecimalType
    shipdate {.sqlName: "l_shipdate".}: DateTime
    shipmode {.sqlName: "l_shipmode".}: string

  KeyArg = object
    key: int64

  RI64 = object
    v: int64
  RI32 = object
    v: int32
  RF64 = object
    v: float64
  RBool = object
    v: bool
  RStr = object
    v: string
  RDate = object
    v: DateTime
  RTs = object
    v: Timestamp
  RDec = object
    v: DecimalType
  RUuid = object
    v: Uuid
  ROptStr = object
    v: Option[string]

# ---------------------------------------------------------------------------
# Data and connections
# ---------------------------------------------------------------------------

echo "DuckDB ", $duckdb_library_version()
let db = newDatabase()
block:
  let setup = db.connect()
  setup.loadTpch("0.1")
  setup.execute("CREATE UNIQUE INDEX customer_pk ON customer (c_custkey)")
  setup.execute(TypedTableSql)
  echo "threads ", setup.value(string,
    "SELECT current_setting('threads')::VARCHAR"),
    ", preserve_insertion_order ", setup.value(string,
    "SELECT current_setting('preserve_insertion_order')::VARCHAR")

proc newCon(cache = true): Connection =
  ## A connection of its own for one case.
  result = db.connect()
  if not cache:
    result.statementCacheSize = 0
  doAssert (result.statementCacheSize > 0) == cache

proc keyRotation(): proc(): int64 =
  ## 1, 2, ..., 15000, 1, 2, ...
  var k = 0'i64
  result = proc(): int64 =
    k = k mod CustomerCount + 1
    k

# ---------------------------------------------------------------------------
# Raw C API floor
# ---------------------------------------------------------------------------

type Validity = ptr UncheckedArray[uint64]

template rowValid(v: Validity, r: int): bool =
  v == nil or ((v[r shr 6] shr (r and 63)) and 1'u64) != 0

proc column(chunk: duckdb_data_chunk, c: int): (pointer, Validity) =
  let vec = duckdb_data_chunk_get_vector(chunk, c.idx_t)
  (duckdb_vector_get_data(vec), cast[Validity](duckdb_vector_get_validity(vec)))

proc requireValid(v: Validity, n: int) =
  if v != nil:
    for r in 0 ..< n:
      if not rowValid(v, r):
        raise newException(ValueError, "NULL in a non-optional column")

proc rawString(data: pointer, r: int): string =
  let s = addr cast[ptr UncheckedArray[duckdb_string_t]](data)[r]
  let length = int(cast[ptr uint32](s)[])
  result = newStringUninit(length)
  if length > 0:
    let src =
      if length <= 12: cast[pointer](cast[uint](s) + 4'u)
      else: cast[pointer](
        cast[ptr struct_duckdb_string_t_value_t_pointer_t](s).ptr_field)
    copyMem(addr result[0], src, length)

proc decimalSpec(res: var duckdb_result, col: int): (int8, int8) =
  ## (scale, width), the argument order of fromDuckDecimal.
  var lt = duckdb_column_logical_type(addr res, col.idx_t)
  result = (int8(duckdb_decimal_scale(lt)), int8(duckdb_decimal_width(lt)))
  duckdb_destroy_logical_type(addr lt)

template forChunks(res: var duckdb_result, chunk, n, body: untyped) =
  while true:
    var chunk = duckdb_fetch_chunk(res)
    if chunk == nil: break
    let n = int(duckdb_data_chunk_get_size(chunk))
    body
    duckdb_destroy_data_chunk(addr chunk)

proc rawQuery(con: Connection, sql: string): duckdb_result =
  doAssert duckdb_query(con.rawHandle, sql.cstring, addr result) ==
    DuckDBSuccess, sql

proc rawPrepare(con: Connection, sql: string): duckdb_prepared_statement =
  doAssert duckdb_prepare(con.rawHandle, sql.cstring, addr result) ==
    DuckDBSuccess, sql

proc rawExecute(stmt: duckdb_prepared_statement, key: int64): duckdb_result =
  doAssert duckdb_bind_int64(stmt, 1, key) == DuckDBSuccess
  if duckdb_execute_prepared(stmt, addr result) != DuckDBSuccess:
    raise newException(AssertionDefect, "execute_prepared key " & $key &
      ": " & $duckdb_result_error(addr result))

proc decodeCustomers(res: var duckdb_result): seq[Customer] =
  let (scale, width) = decimalSpec(res, 5)
  forChunks(res, chunk, n):
    let base = result.len
    result.setLen(base + n)
    for c in 0 .. 7:
      let (data, valid) = column(chunk, c)
      requireValid(valid, n)
      case c
      of 0:
        let xs = cast[ptr UncheckedArray[int64]](data)
        for r in 0 ..< n: result[base + r].custkey = xs[r]
      of 1:
        for r in 0 ..< n: result[base + r].name = rawString(data, r)
      of 2:
        for r in 0 ..< n: result[base + r].address = rawString(data, r)
      of 3:
        let xs = cast[ptr UncheckedArray[int32]](data)
        for r in 0 ..< n: result[base + r].nationkey = xs[r]
      of 4:
        for r in 0 ..< n: result[base + r].phone = rawString(data, r)
      of 5:
        for r in 0 ..< n:
          result[base + r].acctbal = fromDuckDecimal(scale, width, data, r)
      of 6:
        for r in 0 ..< n: result[base + r].mktsegment = rawString(data, r)
      else:
        for r in 0 ..< n: result[base + r].comment = rawString(data, r)

proc decodeLineitems(res: var duckdb_result): seq[Lineitem] =
  let (scale, width) = decimalSpec(res, 1)
  forChunks(res, chunk, n):
    let base = result.len
    result.setLen(base + n)
    for c in 0 .. 3:
      let (data, valid) = column(chunk, c)
      requireValid(valid, n)
      case c
      of 0:
        let xs = cast[ptr UncheckedArray[int64]](data)
        for r in 0 ..< n: result[base + r].orderkey = xs[r]
      of 1:
        for r in 0 ..< n:
          result[base + r].quantity = fromDuckDecimal(scale, width, data, r)
      of 2:
        let xs = cast[ptr UncheckedArray[int32]](data)
        for r in 0 ..< n: result[base + r].shipdate = fromDatetime(xs[r])
      else:
        for r in 0 ..< n: result[base + r].shipmode = rawString(data, r)

proc oneCustomer(res: var duckdb_result): Option[Customer] =
  let rows = decodeCustomers(res)
  duckdb_destroy_result(addr res)
  if rows.len > 1:
    raise newException(ValueError, "more than one row")
  if rows.len == 1: some(rows[0]) else: none(Customer)

template rawTyped(R: typedesc, res: var duckdb_result, data, r,
    readValue: untyped): seq[R] =
  ## One-column result decoded into `seq[R]`; `readValue` reads row `r` of
  ## the vector `data`.
  var dest: seq[R]
  forChunks(res, chunk, n):
    let base = dest.len
    dest.setLen(base + n)
    let (data, valid) = column(chunk, 0)
    requireValid(valid, n)
    for r in 0 ..< n:
      dest[base + r].v = readValue
  duckdb_destroy_result(addr res)
  dest

# ---------------------------------------------------------------------------
# Rows 3 to 8
# ---------------------------------------------------------------------------

block allPage:
  let nimCon = newCon()
  let rawCon = newCon()
  proc nim(): seq[Customer] = nimCon.all(Customer, PageSql)
  proc raw(): seq[Customer] =
    var res = rawQuery(rawCon, PageSql)
    result = decodeCustomers(res)
    duckdb_destroy_result(addr res)
  doAssert nim() == raw() and nim().len == 100
  addCase("all_page_nim", fast, proc() = (var v = nim(); blackBox(v)))
  addCase("all_page_raw", fast, proc() = (var v = raw(); blackBox(v)))

block allCustomer:
  let nimCon = newCon()
  let rawCon = newCon()
  proc nim(): seq[Customer] = nimCon.all(Customer, CustomerSql)
  proc raw(): seq[Customer] =
    var res = rawQuery(rawCon, CustomerSql)
    result = decodeCustomers(res)
    duckdb_destroy_result(addr res)
  doAssert nim() == raw() and nim().len == CustomerCount
  addCase("all_customer_nim", slow, proc() = (var v = nim(); blackBox(v)))
  addCase("all_customer_raw", slow, proc() = (var v = raw(); blackBox(v)))

block allLineitem:
  let nimCon = newCon()
  let rawCon = newCon()
  proc nim(): seq[Lineitem] = nimCon.all(Lineitem, LineitemSql)
  proc raw(): seq[Lineitem] =
    var res = rawQuery(rawCon, LineitemSql)
    result = decodeLineitems(res)
    duckdb_destroy_result(addr res)
  block:
    let a = nim()
    doAssert a.len > 290_000 and a.len == nimCon.value(int64,
      "SELECT count(*) FROM (" & LineitemSql & ")") and a == raw()
  addCase("all_lineitem_nim", slow, proc() = (var v = nim(); blackBox(v)))
  addCase("all_lineitem_raw", slow, proc() = (var v = raw(); blackBox(v)))

# Connections used only to prepare a raw statement live at module level: a
# block-scoped one is destroyed (closed) when its block ends, which leaves the
# statement pointing at a closed connection.
let lookupRawCon = newCon()
let valueRawCon = newCon()

block pointLookups:
  # One raw floor for `one` and every binding form: prepared once, bind, run.
  let rawStmt = rawPrepare(lookupRawCon, OneSql)
  proc raw(k: int64): Option[Customer] =
    var res = rawExecute(rawStmt, k)
    oneCustomer(res)

  let positional = newCon()
  let numbered = newCon()
  let named = newCon()
  let objectCon = newCon()
  let optionCon = newCon()
  let uncached = newCon(cache = false)
  let uncachedRaw = newCon(cache = false)
  proc onePositional(k: int64): Option[Customer] =
    positional.one(Customer, OneSql, (k,))
  proc oneNumbered(k: int64): Option[Customer] =
    numbered.one(Customer, "SELECT * FROM customer WHERE c_custkey = $1", (k,))
  proc oneNamed(k: int64): Option[Customer] =
    named.one(Customer, "SELECT * FROM customer WHERE c_custkey = $key",
      (key: k))
  proc oneObject(k: int64): Option[Customer] =
    objectCon.one(Customer, "SELECT * FROM customer WHERE c_custkey = $key",
      KeyArg(key: k))
  proc oneOption(k: int64): Option[Customer] =
    optionCon.one(Customer, OneSql, (some(k),))
  proc oneUncached(k: int64): Option[Customer] =
    uncached.one(Customer, OneSql, (k,))
  proc rawUncached(k: int64): Option[Customer] =
    var stmt = rawPrepare(uncachedRaw, OneSql)
    var res = rawExecute(stmt, k)
    result = oneCustomer(res)
    duckdb_destroy_prepare(addr stmt)

  for k in [1'i64, 7_500, CustomerCount]:
    let expected = raw(k)
    doAssert expected.isSome and expected.get.custkey == k
    doAssert onePositional(k) == expected and oneNumbered(k) == expected and
      oneNamed(k) == expected and oneObject(k) == expected and
      oneOption(k) == expected and oneUncached(k) == expected and
      rawUncached(k) == expected
  doAssert raw(CustomerCount + 1).isNone
  doAssert positional.statementCacheStats.hits > 0
  doAssert uncached.statementCacheStats.size == 0

  template lookupCase(name: string, f: untyped) =
    let next = keyRotation()
    addCase(name, fast, proc() = (var v = f(next()); blackBox(v)))
  lookupCase("one_nim", onePositional)
  lookupCase("one_raw", raw)
  lookupCase("bind_numbered_nim", oneNumbered)
  lookupCase("bind_named_nim", oneNamed)
  lookupCase("bind_object_nim", oneObject)
  lookupCase("bind_option_nim", oneOption)
  lookupCase("one_uncached_nim", oneUncached)
  lookupCase("one_uncached_raw", rawUncached)

block values:
  let countCon = newCon()
  let nameCon = newCon()
  let countStmt = rawPrepare(valueRawCon, CountSql)
  let nameStmt = rawPrepare(valueRawCon, NameSql)
  proc countNim(k: int64): int64 = countCon.value(int64, CountSql, (k,))
  proc countRaw(k: int64): int64 =
    var res = rawExecute(countStmt, k)
    var rows = 0
    forChunks(res, chunk, n):
      let (data, valid) = column(chunk, 0)
      requireValid(valid, n)
      if n > 0: result = cast[ptr UncheckedArray[int64]](data)[0]
      rows += n
    duckdb_destroy_result(addr res)
    doAssert rows == 1
  proc nameNim(k: int64): string = nameCon.value(string, NameSql, (k,))
  proc nameRaw(k: int64): string =
    var res = rawExecute(nameStmt, k)
    var rows = 0
    forChunks(res, chunk, n):
      let (data, valid) = column(chunk, 0)
      requireValid(valid, n)
      if n > 0: result = rawString(data, 0)
      rows += n
    duckdb_destroy_result(addr res)
    doAssert rows == 1
  for k in [1'i64, 7_500, CustomerCount]:
    doAssert countNim(k) == countRaw(k)
    doAssert nameNim(k) == nameRaw(k) and nameRaw(k).startsWith("Customer#")
  block:
    let next = keyRotation()
    addCase("value_count_nim", fast, proc() = (var v = countNim(next()); blackBox(v)))
  block:
    let next = keyRotation()
    addCase("value_count_raw", fast, proc() = (var v = countRaw(next()); blackBox(v)))
  block:
    let next = keyRotation()
    addCase("value_name_nim", fast, proc() = (var v = nameNim(next()); blackBox(v)))
  block:
    let next = keyRotation()
    addCase("value_name_raw", fast, proc() = (var v = nameRaw(next()); blackBox(v)))

# ---------------------------------------------------------------------------
# Row 9: one column per type, 150k rows
# ---------------------------------------------------------------------------

template typeCase(label, col: string, R: typedesc, data, r,
    readValue: untyped) =
  block:
    let sql = "SELECT " & col & " AS v FROM typed"
    let nimCon = newCon()
    let rawCon = newCon()
    proc nim(): seq[R] = nimCon.all(R, sql)
    proc raw(): seq[R] =
      var res = rawQuery(rawCon, sql)
      rawTyped(R, res, data, r, readValue)
    block:
      let a = nim()
      doAssert a.len == 150_000 and a == raw(), label
    addCase("type_" & label & "_nim", slow, proc() = (var v = nim(); blackBox(v)))
    addCase("type_" & label & "_raw", slow, proc() = (var v = raw(); blackBox(v)))

typeCase("i64", "i64", RI64, data, r):
  cast[ptr UncheckedArray[int64]](data)[r]
typeCase("i32", "i32", RI32, data, r):
  cast[ptr UncheckedArray[int32]](data)[r]
typeCase("f64", "f64", RF64, data, r):
  cast[ptr UncheckedArray[float64]](data)[r]
typeCase("bool", "b", RBool, data, r):
  cast[ptr UncheckedArray[bool]](data)[r]
typeCase("str_short", "s_short", RStr, data, r):
  rawString(data, r)
typeCase("str_long", "s_long", RStr, data, r):
  rawString(data, r)
typeCase("date", "d", RDate, data, r):
  fromDatetime(cast[ptr UncheckedArray[int32]](data)[r])
typeCase("timestamp", "ts", RTs, data, r):
  fromTimestamp(cast[ptr UncheckedArray[int64]](data)[r])
typeCase("uuid", "u", RUuid, data, r):
  fromDuckUuid(cast[ptr UncheckedArray[duckdb_hugeint]](data)[r])

block typeDecimal:
  # DECIMAL needs the column's (scale, width), read once per result.
  let sql = "SELECT dec AS v FROM typed"
  let nimCon = newCon()
  let rawCon = newCon()
  proc nim(): seq[RDec] = nimCon.all(RDec, sql)
  proc raw(): seq[RDec] =
    var res = rawQuery(rawCon, sql)
    let (scale, width) = decimalSpec(res, 0)
    rawTyped(RDec, res, data, r, fromDuckDecimal(scale, width, data, r))
  block:
    let a = nim()
    doAssert a.len == 150_000 and a == raw(), "decimal"
  addCase("type_decimal_nim", slow, proc() = (var v = nim(); blackBox(v)))
  addCase("type_decimal_raw", slow, proc() = (var v = raw(); blackBox(v)))

block typeOptStr:
  # Option[string] with a NULL in every third row: the floor reads validity.
  let sql = "SELECT opt_s AS v FROM typed"
  let nimCon = newCon()
  let rawCon = newCon()
  proc nim(): seq[ROptStr] = nimCon.all(ROptStr, sql)
  proc raw(): seq[ROptStr] =
    var res = rawQuery(rawCon, sql)
    forChunks(res, chunk, n):
      let base = result.len
      result.setLen(base + n)
      let (data, valid) = column(chunk, 0)
      for r in 0 ..< n:
        if rowValid(valid, r):
          result[base + r].v = some(rawString(data, r))
    duckdb_destroy_result(addr res)
  block:
    let a = nim()
    doAssert a.len == 150_000 and a == raw(), "opt_str"
    var nulls = 0
    for x in a:
      if x.v.isNone: inc nulls
    doAssert nulls > 0 and nulls == nimCon.value(int64,
      "SELECT count(*) FROM typed WHERE opt_s IS NULL")
  addCase("type_opt_str_nim", slow, proc() = (var v = nim(); blackBox(v)))
  addCase("type_opt_str_raw", slow, proc() = (var v = raw(); blackBox(v)))

runCases()
