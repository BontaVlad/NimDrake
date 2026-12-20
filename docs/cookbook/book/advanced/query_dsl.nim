import nimib, nimibook
import ../cookbook_theme
import nimdrake
import nimdrake/dsl/queries
import std/algorithm

nbInit(theme = useCookbook)

nbText: """
# Query DSL

`nimdrake/dsl/queries` builds SQL from Nim syntax at compile time. You write
`query(con):` with clauses that look like Nim and get a normal materialized
`QResult` back. Table and column names are not checked at compile time: a typo
is an `OperationError` from DuckDB when the query runs.

```nim
import nimdrake
import nimdrake/dsl/queries
```

Read the result with `echo`, `rows(T)`, or `toSeq(T)` — the same helpers as
any other result; see [Reading Results](../basics/working_with_results.html).
"""

nbText: """
## Select rows with a where clause

Use `query(con):` with `select table(columns)` and `where`. The table in
`select` is the main table.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  con.execute("CREATE TABLE article (id INTEGER, title VARCHAR, views INTEGER)")
  con.execute("""
    INSERT INTO article VALUES
      (1, 'Intro', 10),
      (2, 'Deep dive', 3),
      (3, 'Intro II', 30)
  """)

  let res = query(con):
    select article(id, title, views)
    where views >= ?(10)
    orderby id
  echo res

nbText: """
## Pass values with bound parameters

`?expr` becomes a bound parameter (`$1`, `$2`, ...) and the value is sent
separately from the SQL text. Bound values are safe from SQL injection, and
any Nim expression works: numbers, strings, dates, `Option[T]`, and more.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  con.execute("CREATE TABLE article (id INTEGER, title VARCHAR, views INTEGER)")
  con.execute("""
    INSERT INTO article VALUES
      (1, 'Intro', 10),
      (2, 'Deep dive', 3),
      (3, 'Intro II', 30)
  """)

  let minViews = 5
  let pattern = "Intro%"
  let res = query(con):
    select article(title)
    where views >= ?minViews and title like ?pattern
    orderby title
  echo res

  # A bound value is data, not SQL.
  let untrusted = "x' OR '1'='1"
  let safe = query(con):
    select article(title)
    where title == ?untrusted
  echo "matches for untrusted input: ", safe.len

nbText: """
## Read results as objects

A DSL result supports `toSeq(T)` and `rows(T)` like any other result. Use
field types that match the column types; DuckDB `INTEGER` maps to `int32`.
"""

nbCodeInBlock:
  type Article = object
    id: int32
    title: string
    views: int32

  let con = newDatabase().connect()
  con.execute("CREATE TABLE article (id INTEGER, title VARCHAR, views INTEGER)")
  con.execute("""
    INSERT INTO article VALUES
      (1, 'Intro', 10),
      (2, 'Deep dive', 3),
      (3, 'Intro II', 30)
  """)

  let res = query(con):
    select article(id, title, views)
    orderby id

  let all = res.toSeq(Article)
  echo "rows: ", all.len, ", first: ", all[0].title
  for article in res.rows(Article):
    echo article.id, ": ", article.title, " (", article.views, " views)"

nbText: """
## Get typed rows directly

Add the row type as a second argument to `query` to get a `seq[T]` back
instead of a `QResult`. The columns are decoded with the same rules as
`toSeq(T)`, including `Option[T]` for nullable columns.
"""

nbCodeInBlock:
  type Article = object
    id: int32
    title: string
    views: int32

  let con = newDatabase().connect()
  con.execute("CREATE TABLE article (id INTEGER, title VARCHAR, views INTEGER)")
  con.execute("""
    INSERT INTO article VALUES
      (1, 'Intro', 10),
      (2, 'Deep dive', 3),
      (3, 'Intro II', 30)
  """)

  let articles = query(con, Article):
    select article(id, title, views)
    orderby id

  echo "rows: ", articles.len
  for article in articles:
    echo article.id, ": ", article.title, " (", article.views, " views)"

nbText: """
`query(con):` without a type still returns the materialized `QResult`, so
existing code is unchanged.
"""

nbText: """
## Insert, update and delete

DML works the same way. The result's `rowsChanged` reports how many rows were
affected.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  con.execute("CREATE TABLE item (id INTEGER PRIMARY KEY, name VARCHAR, price DOUBLE)")

  let ins = query(con):
    insert item(id = ?(1), name = ?"shirt", price = ?(9.99))
  echo "inserted: ", ins.rowsChanged

  let upd = query(con):
    update item(price = ?(12.49))
    where id == ?(1)
  echo "updated: ", upd.rowsChanged

  let del = query(con):
    delete item
    where id == ?(1)
  echo "deleted: ", del.rowsChanged

  echo con.execute("SELECT count(*) AS remaining FROM item")

nbText: """
## Filter with in, between and like

Write a range with `in low .. high`; it becomes SQL `between low and high`.
Use `like` or `ilike` for text patterns.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  con.execute("CREATE TABLE article (id INTEGER, title VARCHAR, views INTEGER)")
  con.execute("""
    INSERT INTO article VALUES
      (1, 'Intro', 10),
      (2, 'Deep dive', 3),
      (3, 'Intro II', 30)
  """)

  let res = query(con):
    select article(id, title)
    where id in ?(1) .. ?(3) and title like ?"Intro%"
    orderby id
  echo res

nbText: """
## Join two tables

The `select` table gets alias `t1`, and each `join` table gets `t2`, `t3`, ...
in order. Qualify columns of joined tables with their alias. An empty `()`
adds no columns from the joined table; list the joined columns you want in
`select`.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  con.execute("CREATE TABLE customer (id INTEGER, name VARCHAR)")
  con.execute("CREATE TABLE orders (id INTEGER, customer_id INTEGER, amount DOUBLE)")
  con.execute("INSERT INTO customer VALUES (1, 'Alice'), (2, 'Bob')")
  con.execute("""
    INSERT INTO orders VALUES
      (1, 1, 25.0),
      (2, 1, 60.0),
      (3, 2, 15.0)
  """)

  let res = query(con):
    select customer(name, t2.amount)
    join orders() on t1.id == t2.customer_id
    where t2.amount >= ?(20.0)
    orderby t2.id
  echo res

nbText: """
## Group, filter and sort

Put aggregates in `select`, then add `groupby`, `having`, and `orderby`. SQL's
`*` is written `_`, as in `count(_)`.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  con.execute("CREATE TABLE sale (region VARCHAR, amount DOUBLE)")
  con.execute("""
    INSERT INTO sale VALUES
      ('EU', 100.0),
      ('EU', 50.0),
      ('US', 200.0)
  """)

  let res = query(con):
    select sale(region, sum(amount) as total, count(_) as n)
    groupby(region)
    having sum(amount) > ?(75.0)
    orderby desc(total)
  echo res

nbText: """
## Paginate with limit and offset

Add `orderby` so pages are predictable, then `limit` and `offset`.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  con.execute("CREATE TABLE score (player VARCHAR, score INTEGER)")
  for i in 1 .. 5:
    discard query(con):
      insert score(player = ?("p" & $i), score = ?(i * 10))

  let page = query(con):
    select score(player, score)
    orderby desc(score)
    limit 2 offset 1
  echo page

nbText: """
## Return values from an insert

`returning` makes an `insert` return rows like a `select`. It is only valid
on `insert`.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  con.execute("CREATE TABLE item (id INTEGER PRIMARY KEY, name VARCHAR, price DOUBLE)")

  let res = query(con):
    insert item(id = ?(1), name = ?"shirt", price = ?(9.99))
    returning id
  echo res

nbText: """
## Upsert with onconflict

After `insert`, `onconflict(columns)` followed by `doupdate(...)` updates the
existing row. Use `donothing()` to keep it instead.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  con.execute("CREATE TABLE counter (id INTEGER PRIMARY KEY, views INTEGER)")

  discard query(con):
    insert counter(id = ?(1), views = ?(10))
  discard query(con):
    insert counter(id = ?(2), views = ?(5))

  # id 1 exists: update its views.
  discard query(con):
    insert counter(id = ?(1), views = ?(20))
    onconflict(id)
    doupdate(views = ?(20))

  # id 2 exists: keep the old row.
  discard query(con):
    insert counter(id = ?(2), views = ?(99))
    onconflict(id)
    donothing()

  echo con.execute("SELECT * FROM counter ORDER BY id")

nbText: """
## Reuse a query with a CTE

Declare a common table expression with `with name(select ...)` before the main
query, then use it like a table.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  con.execute("CREATE TABLE article (id INTEGER, title VARCHAR, views INTEGER)")
  con.execute("""
    INSERT INTO article VALUES
      (1, 'Intro', 10),
      (2, 'Deep dive', 3),
      (3, 'Intro II', 30)
  """)

  let res = query(con):
    with popular(select article(id, title, views) where views >= ?(10))
    select popular(id, title, views)
    orderby id
  echo res

nbText: """
## Combine queries with union

`union(a, b)` combines two select queries into one result and removes
duplicates. A set operation must be the whole query; sort the rows yourself
if order matters.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  con.execute("CREATE TABLE article (id INTEGER, title VARCHAR, views INTEGER)")
  con.execute("""
    INSERT INTO article VALUES
      (1, 'Intro', 10),
      (2, 'Deep dive', 3),
      (3, 'Intro II', 30)
  """)

  let res = query(con):
    union(
      select article(title) where views >= ?(10),
      select article(title) where id == ?(1))

  var titles: seq[string]
  for chunk in res.chunks:
    for title in chunk.bindAs(0, DuckType.Varchar):
      titles.add title
  titles.sort()
  echo titles

nbText: """
## Splice raw SQL

`!!"..."` inserts SQL text verbatim. Use it for SQL fragments you control,
such as keywords, casts, or `DATE '...'` literals. Never splice user input;
pass values with `?expr` instead.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  con.execute("CREATE TABLE article (id INTEGER, title VARCHAR, views INTEGER)")
  con.execute("INSERT INTO article VALUES (1, 'Intro', 10)")

  let res = query(con):
    select article(title & !!"', '" & views as label)
    where id == ?(1)
  echo res

nbText: """
## Put it together

A larger query can join tables, group, filter groups, sort, and limit in one
`query` call. Here `department` is `t1` and `employee` is `t2`.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  con.execute("CREATE TABLE department (id INTEGER, name VARCHAR, budget DOUBLE)")
  con.execute("""
    CREATE TABLE employee
      (id INTEGER, name VARCHAR, dept INTEGER, salary DOUBLE)
  """)
  con.execute("INSERT INTO department VALUES (1, 'eng', 500.0), (2, 'sales', 400.0)")
  con.execute("""
    INSERT INTO employee VALUES
      (1, 'Alice', 1, 80.0),
      (2, 'Bob', 1, 60.0),
      (3, 'Carol', 2, 90.0),
      (4, 'Dave', 2, 10.0)
  """)

  let res = query(con):
    select department(name, sum(t2.salary) as payroll)
    join employee() on t1.id == t2.dept
    groupby(t1.name)
    having sum(t2.salary) > ?(50.0)
    orderby desc(payroll)
    limit 10
  echo res

nbSave
