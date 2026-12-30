## Scenario benchmarks: the typed query DSL.
## TPC-H SF0.1 in memory.
##
## Floor: the exact SQL the DSL generates (printed by compiling with
## `-d:debugDslSql`, src/nimdrake/dsl/queries.nim:813, and pasted below),
## run with the same arguments through `con.all` / `con.execute`. So
## `_dsl - _sql` is the DSL's own cost. The cost of `con.all` against the raw
## C API is measured in sc_fetch.nim.
##
## Cases:
##   point   one customer by key, `?k`, typed
##   q1      TPC-H Q1-style grouped aggregate, typed
##   join    TPC-H Q3-style 3-way join + filter + order + limit, typed
##   insert  INSERT one row with arguments
import ../../src/nimdrake
import nimdrake/dsl/queries
import ../tpch_data
import ./harness

type
  CustRow = object
    c_custkey: int64
    c_name: string
    c_acctbal: DecimalType

  Q1Row = object
    l_returnflag: string
    l_linestatus: string
    sum_qty: DecimalType
    avg_qty: float64
    count_order: int64

  JoinRow = object
    c_name: string
    o_orderkey: int64
    l_extendedprice: DecimalType

const
  PointSql = "select t1.c_custkey, t1.c_name, t1.c_acctbal\nfrom customer as t1\nwhere t1.c_custkey = $1"
  Q1Sql = "select t1.l_returnflag, t1.l_linestatus, sum(t1.l_quantity) as sum_qty, avg(t1.l_quantity) as avg_qty, count(t1.l_orderkey) as count_order\nfrom lineitem as t1\nwhere t1.l_shipdate <= DATE '1998-09-02'\ngroup by t1.l_returnflag, t1.l_linestatus\norder by t1.l_returnflag, t1.l_linestatus"
  JoinSql = "select t1.c_name, t2.o_orderkey, t3.l_extendedprice\nfrom customer as t1\ninner join orders as t2 on t1.c_custkey = t2.o_custkey\ninner join lineitem as t3 on t2.o_orderkey = t3.l_orderkey\nwhere t1.c_mktsegment = $1 and t2.o_orderdate < DATE '1995-03-15'\norder by t3.l_extendedprice desc, t2.o_orderkey\nlimit 10"
  InsertSql = "insert into sink(k, s)\nvalues ($1, $2)"

echo "DuckDB ", $duckdb_library_version()
let db = newDatabase()
block:
  let setup = db.connect()
  setup.loadTpch("0.1")
  setup.execute("CREATE UNIQUE INDEX customer_pk ON customer (c_custkey)")
  setup.execute("CREATE TABLE sink (k BIGINT, s VARCHAR)")

let dslCon = db.connect()
let sqlCon = db.connect()
doAssert dslCon.statementCacheSize > 0 and sqlCon.statementCacheSize > 0

proc pointDsl(k: int64): seq[CustRow] =
  query(dslCon, CustRow):
    select customer(c_custkey, c_name, c_acctbal)
    where c_custkey == ?k
proc pointSql(k: int64): seq[CustRow] = sqlCon.all(CustRow, PointSql, (k,))

proc q1Dsl(): seq[Q1Row] =
  query(dslCon, Q1Row):
    select lineitem(l_returnflag, l_linestatus,
                    sum(l_quantity) as sum_qty,
                    avg(l_quantity) as avg_qty,
                    count(l_orderkey) as count_order)
    where l_shipdate <= !!"DATE '1998-09-02'"
    groupby(l_returnflag, l_linestatus)
    orderby(l_returnflag, l_linestatus)
proc q1Sql(): seq[Q1Row] = sqlCon.all(Q1Row, Q1Sql)

proc joinDsl(segment: string): seq[JoinRow] =
  query(dslCon, JoinRow):
    select customer(c_name, t2.o_orderkey, t3.l_extendedprice)
    join orders() on t1.c_custkey == t2.o_custkey
    join lineitem() on t2.o_orderkey == t3.l_orderkey
    where t1.c_mktsegment == ?segment and t2.o_orderdate < !!"DATE '1995-03-15'"
    orderby(desc(t3.l_extendedprice), t2.o_orderkey)
    limit 10
proc joinSql(segment: string): seq[JoinRow] =
  sqlCon.all(JoinRow, JoinSql, (segment,))

var counter = 0'i64
proc insertDsl() =
  inc counter
  let k = counter
  discard query(dslCon):
    insert sink(k = ?k, s = ?"dsl")
proc insertSql() =
  inc counter
  sqlCon.execute(InsertSql, (counter, "sql"))

var key = 0'i64
proc nextKey(): int64 =
  key = key mod 15_000 + 1
  key

# --- startup checks ----------------------------------------------------------

for k in [1'i64, 7_500, 15_000]:
  let r = pointSql(k)
  doAssert r.len == 1 and r[0].c_custkey == k and pointDsl(k) == r
block:
  let a = q1Sql()
  doAssert a.len == 4 and q1Dsl() == a
  let b = joinSql("BUILDING")
  doAssert b.len == 10 and joinDsl("BUILDING") == b
  insertDsl(); insertSql()
  doAssert dslCon.value(int64, "SELECT count(*) FROM sink") == 2

addCase("point_dsl", fast, proc() = (var v = pointDsl(nextKey()); blackBox(v)))
addCase("point_sql", fast, proc() = (var v = pointSql(nextKey()); blackBox(v)))
addCase("q1_dsl", slow, proc() = (var v = q1Dsl(); blackBox(v)))
addCase("q1_sql", slow, proc() = (var v = q1Sql(); blackBox(v)))
addCase("join_dsl", slow, proc() = (var v = joinDsl("BUILDING"); blackBox(v)))
addCase("join_sql", slow, proc() = (var v = joinSql("BUILDING"); blackBox(v)))
addCase("insert_dsl", fast, insertDsl)
addCase("insert_sql", fast, insertSql)

runCases()
