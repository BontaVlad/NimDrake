import nimib, nimibook
import ../cookbook_theme

when defined(features.nimdrake.arrow):
  import nimdrake
  import narrow

nbInit(theme = useCookbook)

nbText: """
# Arrow Interop

NimDrake can export query results as Apache Arrow record batches or tables
through the Arrow C Data Interface and the
[`narrow`](https://github.com/BontaVlad/narrow) package. This is an optional
feature. Install it with the `arrow` feature, or pass
`-d:features.nimdrake.arrow` when building from source, and import both
packages:

```bash
nimble install nimdrake --parser:declarative --features:arrow
```

```nim
import nimdrake
import narrow
```

Use Arrow when the next library already consumes Arrow data. Converting a
small result does not make a query faster by itself.
"""

nbText: """
## Stream record batches

`toArrowStream` keeps the query streaming and yields one Arrow `RecordBatch`
per DuckDB chunk. The example reads column names, values, and NULL flags from
the batches.
"""

when defined(features.nimdrake.arrow):
  nbCodeInBlock:
    let con = newDatabase().connect()
    let stmt = con.newStatement(
      "SELECT seq::BIGINT AS id, " &
      "CASE WHEN seq % 2 = 0 THEN seq::BIGINT ELSE NULL END AS maybe_id " &
      "FROM generate_series(1, 6000) AS t(seq)")

    var rows = 0'i64
    var batches = 0
    var nulls = 0
    var firstId = 0'i64
    for batch in con.executeStreaming(stmt).toArrowStream():
      if batches == 0:
        firstId = batch[0, int64][0]
      inc batches
      rows += batch.nRows
      let maybeIds = batch[1, int64]
      for i in 0 ..< maybeIds.len:
        if maybeIds.isNull(i):
          inc nulls

    echo "batches: ", batches, " rows: ", rows,
      " nulls: ", nulls, " first id: ", firstId
else:
  nbText: """
  ```nim
  let con = newDatabase().connect()
  let stmt = con.newStatement(
    "SELECT seq::BIGINT AS id, " &
    "CASE WHEN seq % 2 = 0 THEN seq::BIGINT ELSE NULL END AS maybe_id " &
    "FROM generate_series(1, 6000) AS t(seq)")

  var rows = 0'i64
  var batches = 0
  var nulls = 0
  var firstId = 0'i64
  for batch in con.executeStreaming(stmt).toArrowStream():
    if batches == 0:
      firstId = batch[0, int64][0]
    inc batches
    rows += batch.nRows
    let maybeIds = batch[1, int64]
    for i in 0 ..< maybeIds.len:
      if maybeIds.isNull(i):
        inc nulls

  echo "batches: ", batches, " rows: ", rows,
    " nulls: ", nulls, " first id: ", firstId
  ```
  """

nbText: """
`toArrowStream` preserves DuckDB's chunk boundaries; the number of batches
depends on DuckDB's vector size. Rows stay in the stream, so memory use is
bounded by one chunk at a time.
"""

nbText: """
## Materialize an Arrow table and query it again

`toArrowTable` consumes the whole result into one Arrow table that owns all
of its record batches. Use it for Arrow APIs that need a complete table or
random access. NimDrake can also turn an Arrow table (or a single
`RecordBatch`) back into a materialized result with `newMaterialized`, then
register it as a view and query it with SQL.
"""

when defined(features.nimdrake.arrow):
  nbCodeInBlock:
    let con = newDatabase().connect()
    let stmt = con.newStatement(
      "SELECT seq::BIGINT AS id, ('item_' || seq::VARCHAR) AS label " &
      "FROM generate_series(1, 3) AS t(seq)")

    let arrowTable = con.executeStreaming(stmt).toArrowTable()
    echo "Arrow rows: ", arrowTable.nRows

    con.register(newMaterialized(arrowTable, con), name = "arrow_input")
    echo con.execute(
      "SELECT id, upper(label) AS label FROM arrow_input ORDER BY id")
else:
  nbText: """
  ```nim
  let con = newDatabase().connect()
  let stmt = con.newStatement(
    "SELECT seq::BIGINT AS id, ('item_' || seq::VARCHAR) AS label " &
    "FROM generate_series(1, 3) AS t(seq)")

  let arrowTable = con.executeStreaming(stmt).toArrowTable()
  echo "Arrow rows: ", arrowTable.nRows

  con.register(newMaterialized(arrowTable, con), name = "arrow_input")
  echo con.execute(
    "SELECT id, upper(label) AS label FROM arrow_input ORDER BY id")
  ```
  """

nbText: """
## Choose the Arrow representation

| Requirement | Use |
| --- | --- |
| Process batches incrementally with bounded memory | `toArrowStream` (`RecordBatch` iterator) |
| Pass one complete table to another Arrow API | `toArrowTable` (`ArrowTable`) |
| Access rows or columns in Nim without an Arrow consumer | NimDrake's typed vectors |

`RecordBatch` values are valid while you process the stream. An `ArrowTable`
keeps its batches alive until it is dropped.
"""

nbSave
