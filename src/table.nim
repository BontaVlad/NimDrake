## Cross-chunk random-access Table API.
##
## Built on a `QResult[Materialized]`, builds a single `offsets` seq once
## so per-row lookup is O(1) for regular chunks and O(log(numChunks)) via
## binary search for irregular chunks.
##
## The `TableVector[kt]` is the typed view, analogous to the per-chunk
## `Vector[kt]` but spanning all chunks.

import std/strformat
import /[types, qresult]

type
  Table* = object ## A materialized, random-access result set spanning all
                  ## chunks; rows are addressed by a global index.
    q: QResult[Materialized]
    offsets: seq[int]
    regularChunkStride: int

  TableVector*[kt: static DuckType] = object ## Typed column view over a
                                             ## `Table`, the cross-chunk
                                             ## analog of `Vector[kt]`.
    t: Table
    colIdx: int
    views: seq[Vector[kt]]

proc initTable*(q: sink QResult[Materialized]): Table =
  ## Wraps a materialized result for global row indexing. Builds the chunk
  ## offset table once and detects a regular positive chunk stride for O(1)
  ## lookups; irregular chunks use binary search.
  result.q = q
  result.offsets = newSeq[int](q.chunks.len + 1)
  for ci in 0 ..< q.chunks.len:
    result.offsets[ci + 1] = result.offsets[ci] + q.chunks[ci].len

  if q.chunks.len > 0:
    let stride = q.chunks[0].len
    if stride > 0:
      var regular = true
      for ci in 1 ..< q.chunks.len:
        let chunkLen = q.chunks[ci].len
        if ci < q.chunks.high:
          if chunkLen != stride:
            regular = false
            break
        elif chunkLen <= 0 or chunkLen > stride:
          regular = false
      if regular:
        result.regularChunkStride = stride

proc initTable*(q: sink QResult[Streaming]): Table {.inline.} =
  ## Materializes a streaming result, then wraps it like `initTable`.
  initTable(q.materialize())

proc initTable*(q: var QResult[Streaming]): Table {.inline.} =
  ## Consumes a named streaming result by moving it; after the call `q` is
  ## moved-from. Equivalent to `initTable(move q)`.
  initTable(move q)

proc len*(t: Table): int {.inline.} =
  ## Total row count across all chunks.
  t.offsets[^1]

proc chunkPosition(t: Table, i: int): (int, int) {.inline.}

proc chunkFor*(t: Table, i: int): (DataChunk, int) {.inline.} =
  ## Resolves global row index `i` to the owning `DataChunk` and offset within
  ## it. Raises `IndexDefect` if `i` is out of range.
  let (ci, off) = t.chunkPosition(i)
  (t.q.chunks[ci], off)

proc chunkPosition(t: Table, i: int): (int, int) {.inline.} =
  ## Resolves a global row to its chunk index and local offset.
  if i < 0 or i >= t.len:
    raise newException(IndexDefect, "row index out of range: " & $i)
  if t.regularChunkStride > 0:
    result = (i div t.regularChunkStride, i mod t.regularChunkStride)
    return
  # Irregular chunks retain the offsets-based binary-search fallback.
  var lo = 0
  var hi = t.q.chunks.len
  while hi - lo > 1:
    let mid = (lo + hi) shr 1
    if i < t.offsets[mid]:
      hi = mid
    else:
      lo = mid
  result = (lo, i - t.offsets[lo])

proc bindAs*(t: Table, idx: int, kt: static DuckType): TableVector[kt] {.inline.} =
  ## Binds column `idx` as a typed `TableVector[kt]`. Raises `ValueError` if
  ## the column does not exist or its kind differs from `kt`.
  if idx < 0 or idx >= t.q.meta.columns.len:
    raise newException(ValueError, "column index out of range: " & $idx)
  let colKind = t.q.meta.columns[idx].kind
  if colKind != kt:
    raise newException(ValueError, "column " & $idx & " is " & $colKind & ", requested " & $kt)
  result.t = t
  result.colIdx = idx
  result.views = newSeq[Vector[kt]](t.q.chunks.len)
  for ci, chunk in t.q.chunks:
    result.views[ci] = chunk.bindAs(idx, kt)

proc bindAs*(t: Table, name: string, kt: static DuckType): TableVector[kt] {.inline.} =
  ## Binds the named column as a typed `TableVector[kt]`; raises `ValueError`
  ## if the name or kind is wrong.
  let idx = t.q.meta.nameIndex[name]
  let colKind = t.q.meta.columns[idx].kind
  if colKind != kt:
    raise newException(ValueError, "column " & name & " is " & $colKind & ", requested " & $kt)
  bindAs(t, idx, kt)

proc len*(v: TableVector): int {.inline.} =
  ## Row count of the underlying table.
  v.t.len

proc `[]`*[kt: static DuckType](v: TableVector[kt], i: int): nimOf(kt) {.inline.} =
  ## Global-index element access with the `qresult` `[]` semantics: NULL rows
  ## yield `default(nimOf(kt))`. Raises `IndexDefect` out of range.
  let (ci, off) = v.t.chunkPosition(i)
  let vec = addr v.views[ci]
  if validAt(vec[], off):
    readAt[kt](vec, off)
  else:
    default(nimOf(kt))

iterator items*[kt: static DuckType](v: TableVector[kt]): nimOf(kt) =
  ## Iterates rows top to bottom; NULL rows yield `default(nimOf(kt))`.
  for ci in 0 ..< v.t.q.chunks.len:
    let vec = addr v.views[ci]
    for j in 0 ..< vec[].length:
      if validAt(vec[], j): yield readAt[kt](vec, j)
      else: yield default(nimOf(kt))

proc toSeq*[kt: static DuckType](v: TableVector[kt]): seq[nimOf(kt)] =
  ## Materializes the whole column; NULL rows become `default(nimOf(kt))`.
  result = newSeqOfCap[nimOf(kt)](v.len)
  for ci in 0 ..< v.t.q.chunks.len:
    let vec = addr v.views[ci]
    for li in 0 ..< vec[].length:
      if validAt(vec[], li): result.add readAt[kt](vec, li)
      else: result.add default(nimOf(kt))

proc borrow*[kt: static DuckType](v: TableVector[kt], i: int): DuckStringRef {.inline.} =
  ## Zero-copy borrowed view of the cell at global index `i` (varchar/blob);
  ## the borrowed pointer stays valid while the table is alive.
  let (ci, off) = v.t.chunkPosition(i)
  borrowAt[kt](addr v.views[ci], off)

proc valid*[kt: static DuckType](v: TableVector[kt], i: int): bool {.inline.} =
  ## Whether the cell at global index `i` is non-NULL.
  let (ci, off) = v.t.chunkPosition(i)
  validAt((addr v.views[ci])[], off)
