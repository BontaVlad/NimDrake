## Optional `arraymancer` integration: expose Nim tensors as scanable DuckDB
## views via `register`. Only compiled with the `--features:tensor` feature
## flag; see `nimdrake.nimble`.
when defined(features.nimdrake.tensor):
  import arraymancer/tensor
  import std/[strformat]
  import ../[ffi, database, types, qresult, table_scan]

  type
    TensorSource*[T] = ref object
      tensor: Tensor[T]
      colNames: seq[string]

  template tensorDT(T: typedesc): DuckType =
    ## Delegates to the canonical type mapping; unsupported element types get
    ## `colDuckTypeOf`'s compile-time error.
    colDuckTypeOf(T)

  proc columns*[T](s: TensorSource[T]): seq[Column] =
    let ncols = s.tensor.shape[1]
    result = newSeq[Column](ncols)
    let lt = newLogicalType(tensorDT(T))
    for j in 0 ..< ncols:
      let name =
        if j < s.colNames.len: s.colNames[j]
        else: fmt"col_{j}"
      result[j] = Column(idx: j, name: name, kind: tensorDT(T), ltype: lt)

  proc cardinality*[T](s: TensorSource[T]): Cardinality =
    knownCardinality(s.tensor.shape[0], true)

  proc writeTensorColumn[T](
      dstChunk: duckdb_data_chunk, colIdx: int,
      t: Tensor[T], startRow, n: int
  ) =
    ## Copies `n` rows of column `colIdx` into the chunk, reading the tensor's
    ## buffer directly so slices and row- or column-major layouts all work.
    let source = t.unsafe_raw_offset()
    let base = colIdx * t.strides[1]
    let stride = t.strides[0]
    var w = vector[tensorDT(T)](dstChunk, colIdx, n)
    for i in 0 ..< n:
      w[i] = source[base + (startRow + i) * stride]

  proc newFiller*[T](s: TensorSource[T]): FillFn =
    var row = 0
    let nrows = s.tensor.shape[0]
    let ncols = s.tensor.shape[1]
    result = proc(chunk: duckdb_data_chunk): int {.closure, gcsafe.} =
      if row >= nrows: return 0
      let n = min(VECTOR_SIZE.int, nrows - row)
      for ci in 0 ..< ncols:
        writeTensorColumn(chunk, ci, s.tensor, row, n)
      row += n
      return n

  proc registerTensor*[T](con: Connection, name: string, t: Tensor[T];
      colNames: seq[string] = @[]) =
    let ncols = t.shape[1]
    var names = colNames
    if names.len == 0:
      names = newSeq[string](ncols)
      for j in 0 ..< ncols:
        names[j] = fmt"col_{j}"
    let src = TensorSource[T](tensor: t, colNames: names)
    registerImpl(con, name, src)

else:
  template registerTensor*(con: untyped, name: string, tensor: untyped,
      colNames: untyped = @[]) =
    {.error: "registerTensor requires -d:features.nimdrake.tensor and arraymancer".}
