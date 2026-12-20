## SQL DDL generation and named-type creation for Nim models.
##
## `sqlTypeFor` renders a Nim type as DuckDB SQL text, `logicalTypeFor` builds
## the matching DuckDB logical type, and `createTable` / `createType` execute
## the corresponding DDL on a connection. Identifiers are quoted with
## `quoteIdent` and enum labels are escaped automatically.
##
## Beyond the scalar mappings, `seq[T]` renders as `LIST`, `Option[T]` as its
## value type, `DecimalType` as `DECIMAL(18,3)` by default (or the width/scale
## from the `duckDecimal(width, scale)` field pragma), `Table[K, V]` and
## `OrderedTable[K, V]` as `MAP(K, V)`, and objects/tuples as `STRUCT`.

import std/[macros, options, strutils, tables]

import nint128
import uuid4

import ./compatibility/decimal_compat
import ./database
import ./ffi
import ./qresult
import ./query
import ./types

template duckDecimal*(width, scale: static int) {.pragma.}
  ## Sets the DuckDB `DECIMAL(width, scale)` precision for a `DecimalType`
  ## field, directly or inside `Option`/`seq` wrappers. `width` must be in
  ## 1..38 and `scale` in 0..width; both are checked at compile time.

when defined(nimHasFieldCustomPragmas):
  proc fieldCustomPragmas(field: NimNode): NimNode {.
      magic: "SymCustomPragmas", noSideEffect.}

proc findFieldPragmaInObject(node: NimNode, fieldName: string): NimNode =
  ## Fallback for Nim versions without `SymCustomPragmas`: searches the
  ## object AST for `fieldName` and returns its pragma node.
  case node.kind
  of nnkIdentDefs:
    for i in 0 ..< node.len - 2:
      let nameNode = node[i]
      if nameNode.kind == nnkPragmaExpr and $nameNode[0] == fieldName:
        return nameNode[1]
  of nnkRecList, nnkRecCase, nnkRecWhen:
    for child in node:
      result = findFieldPragmaInObject(child, fieldName)
      if result != nil:
        return
  else:
    discard

macro decimalPragmaArgs(field: typed): untyped =
  ## Expands to `(width, scale)` from the field's `duckDecimal` pragma.
  var pragmas: NimNode = nil
  let fieldSym = if field.kind == nnkDotExpr: field[1] else: field
  when defined(nimHasFieldCustomPragmas):
    pragmas = fieldCustomPragmas(fieldSym)
  else:
    {.push warning[Deprecated]: off.}
    let owner = fieldSym.owner
    {.pop.}
    let impl = owner.getImpl
    if impl.kind == nnkTypeDef:
      pragmas = findFieldPragmaInObject(impl[2], $fieldSym)
  if pragmas == nil:
    error("duckDecimal pragma not found for field " & field.repr, field)
  for p in pragmas:
    if p.kind in {nnkCall, nnkCommand} and p.len >= 3 and
        p[0].eqIdent("duckDecimal"):
      return newTree(nnkTupleConstr, p[1], p[2])
  error("duckDecimal pragma not found for field " & field.repr, field)

template optionInner[U](_: typedesc[Option[U]]): typedesc = U
template seqInner[U](_: typedesc[seq[U]]): typedesc = U

proc isDecimalFieldType(T: typedesc): bool {.compileTime.} =
  when T is DecimalType:
    true
  elif T is Option:
    isDecimalFieldType(optionInner(T))
  elif T is seq:
    (not (T is seq[byte])) and isDecimalFieldType(seqInner(T))
  else:
    false

template validateDecimalPragma(T: typedesc, width, scale: static int) =
  when not isDecimalFieldType(T):
    {.error: "duckDecimal pragma requires DecimalType (directly or inside Option/seq); got " & $T.}
  elif width < 1 or width > 38:
    {.error: "duckDecimal width must be in 1..38; got " & $width.}
  elif scale < 0 or scale > width:
    {.error: "duckDecimal scale must be in 0..width; got " & $scale &
      " for width " & $width.}

template mapKeyType[K, V](_: typedesc[Table[K, V]]): typedesc = K
template mapValueType[K, V](_: typedesc[Table[K, V]]): typedesc = V
template mapKeyType[K, V](_: typedesc[OrderedTable[K, V]]): typedesc = K
template mapValueType[K, V](_: typedesc[OrderedTable[K, V]]): typedesc = V

proc quoteIdent*(name: string): string =
  ## Quotes `name` as a double-quoted SQL identifier, escaping embedded quotes.
  result = "\""
  for character in name:
    if character == '"':
      result.add("\"\"")
    else:
      result.add(character)
  result.add('"')

proc logicalTypeForImpl[T](_: typedesc[T], width, scale: static int): LogicalType

proc structLogicalTypeOf[T: object | tuple](_: typedesc[T]): LogicalType

proc logicalTypeFor*[T](_: typedesc[T]): LogicalType =
  ## The DuckDB logical type for Nim type `T`: scalars map via `toDuckType`,
  ## `seq[T]` becomes LIST, `Option[T]` unwraps, enums become ENUM types with
  ## the `$` labels, `DecimalType` becomes DECIMAL(18, 3) (or the width/scale
  ## from a field's `duckDecimal` pragma), `Table[K, V]`/`OrderedTable[K, V]`
  ## become MAP(K, V), and objects/tuples without a scalar mapping become
  ## STRUCT. Raises at compile time for unsupported types.
  logicalTypeForImpl(T, 18, 3)

proc logicalTypeForImpl[T](_: typedesc[T], width, scale: static int): LogicalType =
  when T is DecimalType:
    newLogicalType(duckdb_create_decimal_type(uint8(width), uint8(scale)))
  elif T is seq[byte]:
    newLogicalType(DuckType.Blob)
  elif T is seq:
    type Element = typeof(default(T)[0])
    newLogicalType(duckdb_create_list_type(
      logicalTypeForImpl(Element, width, scale).handle))
  elif T is Option:
    type Value = typeof(default(T).get())
    logicalTypeForImpl(Value, width, scale)
  elif T is Table or T is OrderedTable:
    type Key = mapKeyType(T)
    type Value = mapValueType(T)
    newLogicalType(duckdb_create_map_type(
      logicalTypeFor(Key).handle, logicalTypeFor(Value).handle))
  elif T is enum:
    var labels: seq[string]
    for value in low(T)..high(T):
      labels.add($value)
    var labelPointers = newSeq[cstring](labels.len)
    for index, label in labels:
      labelPointers[index] = label.cstring
    newLogicalType(duckdb_create_enum_type(
      addr labelPointers[0], labels.len.idx_t))
  elif T is object:
    const kind = toDuckType(T)
    when kind == DuckType.Invalid:
      structLogicalTypeOf(T)
    else:
      newLogicalType(kind)
  elif T is tuple:
    structLogicalTypeOf(T)
  else:
    const kind = toDuckType(T)
    when kind == DuckType.Invalid:
      {.error: "logicalTypeFor: unsupported type " & $T.}
    else:
      newLogicalType(kind)

proc structLogicalTypeOf[T: object | tuple](_: typedesc[T]): LogicalType =
  ## A STRUCT logical type whose children mirror the fields of `T`.
  var value: T
  var childNames: seq[string]
  var childTypes: seq[LogicalType]
  for name, field in fieldPairs(value):
    let index = childNames.len
    childNames.add(if name.len == 0: "field" & $index else: name)
    when hasCustomPragma(field, duckDecimal):
      const pragma = decimalPragmaArgs(field)
      validateDecimalPragma(typeof(field), pragma[0], pragma[1])
      childTypes.add(logicalTypeForImpl(typeof(field), pragma[0], pragma[1]))
    else:
      childTypes.add(logicalTypeFor(typeof(field)))

  if childTypes.len == 0:
    raise newException(ValueError, "cannot create an empty STRUCT for " & $T)

  var handles = newSeq[duckdb_logical_type](childTypes.len)
  var names = newSeq[cstring](childNames.len)
  for index in 0..<childTypes.len:
    handles[index] = childTypes[index].handle
    names[index] = childNames[index].cstring
  result = newLogicalType(duckdb_create_struct_type(
    addr handles[0], addr names[0], handles.len.idx_t))

proc sqlTypeName(kind: DuckType): string =
  case kind
  of DuckType.Boolean: "BOOLEAN"
  of DuckType.TinyInt: "TINYINT"
  of DuckType.SmallInt: "SMALLINT"
  of DuckType.Integer: "INTEGER"
  of DuckType.BigInt: "BIGINT"
  of DuckType.UTinyInt: "UTINYINT"
  of DuckType.USmallInt: "USMALLINT"
  of DuckType.UInteger: "UINTEGER"
  of DuckType.UBigInt: "UBIGINT"
  of DuckType.Float: "FLOAT"
  of DuckType.Double: "DOUBLE"
  of DuckType.Varchar: "VARCHAR"
  of DuckType.Blob: "BLOB"
  of DuckType.HugeInt: "HUGEINT"
  of DuckType.UHugeInt: "UHUGEINT"
  of DuckType.UUID: "UUID"
  of DuckType.Timestamp: "TIMESTAMP"
  of DuckType.Time: "TIME"
  of DuckType.Interval: "INTERVAL"
  else:
    raise newException(ValueError, "no SQL name for " & $kind)

proc sqlTypeForImpl[T](_: typedesc[T], width, scale: static int): string

proc sqlTypeFor*[T](_: typedesc[T]): string =
  ## The DuckDB SQL type name for Nim type `T`, mirroring `logicalTypeFor`:
  ## e.g. `sqlTypeFor(seq[int32]) == "INTEGER[]"`, `sqlTypeFor(DecimalType) ==
  ## "DECIMAL(18,3)"` and `sqlTypeFor(Table[string, int32]) ==
  ## "MAP(VARCHAR, INTEGER)"`. A `duckDecimal(width, scale)` pragma on an
  ## object field selects that field's decimal precision. Raises `ValueError`
  ## for scalar kinds without an SQL name and fails at compile time for
  ## unsupported types.
  sqlTypeForImpl(T, 18, 3)

proc sqlStructFields[T](_: typedesc[T]): string =
  var value: T
  var fields: seq[string]
  for name, field in fieldPairs(value):
    let index = fields.len
    let fieldName = if name.len == 0: "field" & $index else: name
    when hasCustomPragma(field, duckDecimal):
      const pragma = decimalPragmaArgs(field)
      validateDecimalPragma(typeof(field), pragma[0], pragma[1])
      fields.add(quoteIdent(fieldName) & " " &
        sqlTypeForImpl(typeof(field), pragma[0], pragma[1]))
    else:
      fields.add(quoteIdent(fieldName) & " " & sqlTypeFor(typeof(field)))
  fields.join(", ")

proc sqlStructType[T](_: typedesc[T]): string =
  "STRUCT(" & sqlStructFields(T) & ")"

proc sqlTypeForImpl[T](_: typedesc[T], width, scale: static int): string =
  when T is DecimalType:
    "DECIMAL(" & $width & "," & $scale & ")"
  elif T is seq[byte]:
    "BLOB"
  elif T is seq:
    type Element = typeof(default(T)[0])
    sqlTypeForImpl(Element, width, scale) & "[]"
  elif T is Option:
    type Value = typeof(default(T).get())
    sqlTypeForImpl(Value, width, scale)
  elif T is Table or T is OrderedTable:
    type Key = mapKeyType(T)
    type Value = mapValueType(T)
    "MAP(" & sqlTypeFor(Key) & ", " & sqlTypeFor(Value) & ")"
  elif T is enum:
    var labels: seq[string]
    for value in low(T)..high(T):
      labels.add("'" & ($value).replace("'", "''") & "'")
    "ENUM (" & labels.join(", ") & ")"
  elif T is object:
    const kind = toDuckType(T)
    when kind == DuckType.Invalid:
      sqlStructType(T)
    else:
      sqlTypeName(kind)
  elif T is tuple:
    sqlStructType(T)
  else:
    const kind = toDuckType(T)
    when kind == DuckType.Invalid:
      {.error: "sqlTypeFor: unsupported type " & $T.}
    else:
      sqlTypeName(kind)

# Table and named-type creation

proc createTable*[T: object](connection: Connection, tableName: string,
                             _: typedesc[T], orReplace = false) =
  ## Creates a table whose columns mirror the fields of object `T`. Field
  ## types use the same mapping as `sqlTypeFor`, including `DecimalType`
  ## (default `DECIMAL(18,3)` or the field's `duckDecimal` pragma) and
  ## `Table`/`OrderedTable` fields as `MAP`.
  discard connection.execute(
    (if orReplace: "CREATE OR REPLACE TABLE " else: "CREATE TABLE ") &
    quoteIdent(tableName) & " (" & sqlStructFields(T) & ")")

proc createdTypeLogicalType(connection: Connection,
                            typeName: string): LogicalType =
  ## The logical type of an existing named type, fetched by round-tripping
  ## `SELECT NULL::<name>` through the connection.
  let resultSet = connection.execute(
    "SELECT NULL::" & quoteIdent(typeName) & " AS __nimdrake_type")
  resultSet.column(0).ltype

proc createType*[T](connection: Connection, _: typedesc[T],
                    typeName: string = $T,
                    orReplace = false): LogicalType =
  ## Creates a persistent named alias for the mapped type of `T`: a STRUCT
  ## for objects and tuples, an ENUM for Nim enums, `DECIMAL` for
  ## `DecimalType` (honoring `duckDecimal` field pragmas inside objects), or
  ## `MAP` for `Table`/`OrderedTable`. Returns the logical type of the created
  ## name (see `createdTypeLogicalType`).
  result = logicalTypeFor(T)
  discard connection.execute(
    (if orReplace: "CREATE OR REPLACE TYPE " else: "CREATE TYPE ") &
    quoteIdent(typeName) & " AS " & sqlTypeFor(T))

proc createAliasType*(connection: Connection, aliasName, baseType: string,
                      orReplace = false): LogicalType =
  ## Creates a named alias for the raw SQL type `baseType` and returns its
  ## logical type. `baseType` is spliced into the statement verbatim.
  discard connection.execute(
    (if orReplace: "CREATE OR REPLACE TYPE " else: "CREATE TYPE ") &
    quoteIdent(aliasName) & " AS " & baseType
  )
  connection.createdTypeLogicalType(aliasName)

proc createUnionType*(connection: Connection, typeName, membersDDL: string,
                      orReplace = false): LogicalType =
  ## Creates a UNION type from raw member DDL (e.g.
  ## `"number INTEGER, string VARCHAR"`) and returns its logical type. Both
  ## arguments are spliced into the statement verbatim.
  discard connection.execute(
    (if orReplace: "CREATE OR REPLACE TYPE " else: "CREATE TYPE ") &
    quoteIdent(typeName) & " AS UNION(" & membersDDL & ")"
  )
  connection.createdTypeLogicalType(typeName)
