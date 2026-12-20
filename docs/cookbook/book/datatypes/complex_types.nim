import nimib, nimibook
import ../cookbook_theme
import nimdrake
import std/tables

nbInit(theme = useCookbook)

nbText: """
# Lists, Structs and Maps

Read and write nested DuckDB values: `LIST`, `STRUCT`, `MAP`, `ARRAY` and
`UNION`. Start with object mapping; use typed column views or `NimValue` when
the column shape is dynamic or known only at runtime.
"""

nbText: """
## Map lists and structs into objects

For a known row shape, `toSeq(T)` and `rows(T)` handle list and struct fields
directly. Link the fields by name as described in
[Objects and Rows](struct_mapping.html).
"""

nbCodeInBlock:
  type Item = object
    sku: string
    qty: int32
  type Order = object
    id: int64
    tags: seq[string]
    item: Item

  let con = newDatabase().connect()
  let order = con.execute("""
    SELECT 1::BIGINT AS id, ['rush', 'gift'] AS tags,
      {'sku': 'A1', 'qty': 2::INTEGER} AS item
  """).toSeq(Order)[0]

  echo order.id, " ", order.tags, " ", order.item.sku, " x", order.item.qty

nbText: """
`seq` fields map to `LIST` columns and nested objects map to `STRUCT`. Maps and
unions need the typed views below.
"""

nbText: """
## Walk a value of unknown shape with NimValue

`scalar()` returns the first cell of column 0 as a `NimValue`. Use
`toNimValue(chunk.vector(i), row)` when you need a specific cell, or
`toNimValues(chunk.vector(i))` for a whole column. A `NimValue` is one tagged
object whose `kind` says which field holds the data.
"""

nbCodeInBlock:
  let con = newDatabase().connect()

  let doc = con.execute("SELECT {'name': 'Ada', 'scores': [10, 20]} AS doc").scalar()
  echo doc.kind
  for (key, value) in doc.fields:
    echo key, " [", value.kind, "] = ", value

  let attrs = con.execute("SELECT MAP {'x': 1, 'y': 2} AS m").scalar()
  for (k, v) in attrs.mapVal:
    echo k.strVal, " -> ", v.intVal

  for chunk in con.execute("SELECT [10, 20] AS xs"):
    echo chunk.vector(0).toNimValue(0).kind

nbText: """
## Read lists as seqs

`bindAs(seq[T])` returns a `ListView` for a `LIST` column. Index it by row to
build a Nim `seq`, or call `borrowList(row)` for a zero-copy view into the
chunk.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  for chunk in con.execute("SELECT [10, 20, 30] AS nums"):
    let nums = chunk.vector(0).bindAs(seq[int32])
    echo nums[0]
    let view = nums.borrowList(0)
    echo view.len, " first=", view[0]

nbText: """
## Read maps as tables

Map columns bind to `OrderedTable[K, V]` or `Table[K, V]`. `borrowMap(row)`
returns a zero-copy `MapRowView` with `[]`, `contains`, `getOrDefault`,
`pairs`, `keys` and `values`.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  for chunk in con.execute("SELECT MAP(['a', 'b'], [10, 20]) AS m"):
    let m = chunk.vector(0).bindAs(OrderedTable[string, int32])
    echo m[0]
    let view = m.borrowMap(0)
    echo view["a"], " ", view["b"]

nbText: """
## Read fixed-size arrays

`ARRAY` columns bind with `bindAsArray(childKind)`. The view reports
`arraySize` and supports indexed rows and `borrowArray(row)`.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  for chunk in con.execute("SELECT ARRAY[1, 2, 3]::INT[3] AS arr"):
    let arr = chunk.vector(0).bindAsArray(DuckType.Integer)
    echo arr.arraySize, " ", arr[0]
    let view = arr.borrowArray(0)
    echo view.len, " ", view[2]

nbText: """
## Read struct fields by name

Bind a `STRUCT` column with `bindAs(DuckType.Struct)` and reach its children
with `structChild(name, kind)`. The cache overload binds the child vector once
per chunk; call it outside the row loop. Omit the kind to get a type-erased
`ColumnView`.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  for chunk in con.execute(
      "SELECT {'name': 'Alice', 'age': 30}::STRUCT(name VARCHAR, age INTEGER) AS s"):
    let s = chunk.vector(0).bindAs(DuckType.Struct)
    let nameCol = s.structChild("name", DuckType.Varchar)
    let ageCol = s.structChild("age", DuckType.Integer)
    echo nameCol[0], " is ", ageCol[0]

nbText: """
## Read union values

`toUnion` turns a `UNION` column into one `(memberName, NimValue)` pair per
row; index the bound union vector for a single row.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  for chunk in con.execute("SELECT union_value(num := 99) AS v"):
    let v = chunk.vector(0).bindAs(DuckType.Union)
    for (name, value) in toUnion(v):
      echo name, " = ", value

nbText: """
## Read strings and blobs without copying

`borrow` and `borrowItems` return views into DuckDB's buffers instead of
allocating a Nim string or blob per cell. Use them in hot loops that consume
each value before moving on; a view is valid only while its chunk is alive.
For `DECIMAL` and `UUID`, `borrowDecimal` and `borrowUuid` skip the wrapper
allocation.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  for chunk in con.execute("SELECT 'hello' AS word UNION ALL SELECT 'world'"):
    let words = chunk.vector(0).bindAs(DuckType.Varchar)
    for i in 0 ..< words.len:
      let cell = words.borrow(i)
      echo cell.len, " ", cell.toString

nbText: """
## Materialize whole columns with toList and toMap

`toList[childKind]` and `toMap[keyKind, valueKind]` turn a whole `LIST` or
`MAP` column into sequences of Nim containers. They need a non-complex child
kind; use `toNimValue` for nested complex children.
"""

nbCodeInBlock:
  let con = newDatabase().connect()

  for chunk in con.execute(
      "SELECT [seq, seq + 1, seq + 2] FROM generate_series(1, 3) AS t(seq)"):
    let listCol = chunk.bindAs(0, DuckType.List)
    echo toList[DuckType.BigInt](listCol)

  for chunk in con.execute("SELECT MAP(['a', 'b'], [10, 20])"):
    let mapCol = chunk.bindAs(0, DuckType.Map)
    echo toMap[DuckType.Varchar, DuckType.Integer](mapCol)

nbText: """
## Write nested values into a table

The easy path is typed `appendRows` with an object: `seq[T]`, object and tuple
fields map to LIST and STRUCT columns, and `Table`/`OrderedTable` fields map to
MAP. `createTable` creates the matching LIST and STRUCT columns from the type.
"""

nbCodeInBlock:
  type Info = object
    a: int64
    ok: bool

  type Doc = object
    tags: seq[string]
    info: Info

  let con = newDatabase().connect()
  con.createTable("doc", Doc)
  con.appendRows("doc", @[
    Doc(tags: @["x", "y"], info: Info(a: 7, ok: true)),
  ])

  let doc = con.execute("SELECT * FROM doc").toSeq(Doc)[0]
  echo doc.tags, " ", doc.info.a, " ", doc.info.ok

nbText: """
When the shape is dynamic, write `seq[seq[NimValue]]` rows instead: each value
is filled from the target column's schema, so lists, structs, maps, enums and
unions work. SQL literals such as `['a']` and `{'a': 1}` also insert nested
values directly.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  con.execute("CREATE TABLE doc (tags VARCHAR[], info STRUCT(a BIGINT, ok BOOLEAN))")

  let row = @[
    NimValue(kind: nvList, listVal: @[
      NimValue(kind: nvString, strVal: "x"),
      NimValue(kind: nvString, strVal: "y"),
    ]),
    NimValue(kind: nvStruct, fields: @[
      ("a", NimValue(kind: nvInt, intVal: 7)),
      ("ok", NimValue(kind: nvBool, boolVal: true)),
    ]),
  ]
  con.appendRows("doc", @[row])

  for chunk in con.execute("SELECT * FROM doc"):
    echo chunk.vector(0).toNimValue(0), " ", chunk.vector(1).toNimValue(0)

nbText: """
## Under the hood: listEntry and listChild

`listEntry(row)` returns the `(offset, length)` slice of the child vector for
one row, and `listChild()` returns that child vector. The typed views above
call these helpers once per chunk; use them directly only in low-level code.
"""

nbCodeInBlock:
  let con = newDatabase().connect()
  for chunk in con.execute("SELECT [10, 20, 30] AS nums"):
    let listCol = chunk.vector(0).bindAs(DuckType.List)
    let child = listCol.listChild().bindAs(DuckType.Integer)
    let (offset, length) = listCol.listEntry(0)
    for j in int(offset) ..< int(offset + length):
      echo child[j]

nbSave
