import nimib, nimibook
import ../cookbook_theme

when defined(features.nimdrake.tensor):
  import nimdrake
  import arraymancer

nbInit(theme = useCookbook)

nbText: """
# Arraymancer Tensors

With the optional `tensor` feature, `registerTensor` exposes a 2D Arraymancer
tensor as a DuckDB view so you can query it with SQL. It needs `arraymancer`
installed and the feature enabled when compiling
(`-d:features.nimdrake.tensor`).

```nim
import nimdrake
import arraymancer
```

Registration takes a connection, a view name, a 2D tensor, and optional column
names. The first dimension is the row count and the second is the column
count; the element type becomes the DuckDB column type.
"""

nbText: """
## Register a tensor with column names

Pass one column name per tensor column. Here an `int32` tensor becomes a view
with three `INTEGER` columns.
"""

when defined(features.nimdrake.tensor):
  nbCodeInBlock:
    let con = newDatabase().connect()
    let scores = [[1'i32, 2, 3], [4, 5, 6]].toTensor()

    con.registerTensor("scores", scores, @["a", "b", "c"])
    echo con.execute("SELECT a, b, c FROM scores ORDER BY a")
else:
  nbText: """
  ```nim
  let con = newDatabase().connect()
  let scores = [[1'i32, 2, 3], [4, 5, 6]].toTensor()

  con.registerTensor("scores", scores, @["a", "b", "c"])
  echo con.execute("SELECT a, b, c FROM scores ORDER BY a")
  ```
  """

nbText: """
## Use default column names

Omit `colNames` to name the columns `col_0`, `col_1`, ... Here a `float64`
tensor becomes `DOUBLE` columns.
"""

when defined(features.nimdrake.tensor):
  nbCodeInBlock:
    let con = newDatabase().connect()
    let prices = [[1.5'f64, 2.5], [3.5, 4.5]].toTensor()

    con.registerTensor("prices", prices)
    echo con.execute("SELECT col_0, col_1 FROM prices ORDER BY col_0")
else:
  nbText: """
  ```nim
  let con = newDatabase().connect()
  let prices = [[1.5'f64, 2.5], [3.5, 4.5]].toTensor()

  con.registerTensor("prices", prices)
  echo con.execute("SELECT col_0, col_1 FROM prices ORDER BY col_0")
  ```
  """

nbText: """
## Keep in mind

`registerTensor` accepts two-dimensional tensors only. An SQL query does not
promise a row order unless you add `ORDER BY`. Treat the tensor as read-only
after registration. The view lives only as long as its database; it is not
written to disk.
"""

nbSave
