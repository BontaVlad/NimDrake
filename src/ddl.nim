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
##
## Table columns can carry field pragmas: `sqlName` renames the column (or
## nested STRUCT member), `primaryKey`, `notNull` and `unique` add column
## constraints, and `sqlDefault` adds a raw SQL `DEFAULT` expression. Constraint
## pragmas are only valid on top-level `createTable` columns; `sqlName` and
## `duckDecimal` also work on nested STRUCT fields.

import std/[macros, options, strutils, tables, typetraits]

import nint128
import ./compatibility/uuid4_compat

import ./compatibility/decimal_compat
import ./database
import ./ffi
import ./field_pragmas
import ./field_writers
import ./qresult
import ./query
import ./types
from ./fetch import value

export field_pragmas
export enumValues, enumLabels, enumPosition, enumAt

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

proc logicalTypeForImpl[T](_: typedesc[T], width, scale: static int,
                           nested: static bool): LogicalType

proc structLogicalTypeOf[T: object | tuple](_: typedesc[T],
                                            nested: static bool): LogicalType

proc logicalTypeFor*[T](_: typedesc[T]): LogicalType =
  ## The DuckDB logical type for Nim type `T`: scalars map via `toDuckType`,
  ## `seq[T]` becomes LIST, `Option[T]` unwraps, enums become ENUM types with
  ## the `$` labels, `DecimalType` becomes DECIMAL(18, 3) (or the width/scale
  ## from a field's `duckDecimal` pragma), `Table[K, V]`/`OrderedTable[K, V]`
  ## become MAP(K, V), and objects/tuples without a scalar mapping become
  ## STRUCT (field names honor `sqlName`; constraint pragmas are ignored at
  ## top level and rejected on nested STRUCT fields). Raises at compile time
  ## for unsupported types.
  logicalTypeForImpl(T, 18, 3, false)

proc logicalTypeForImpl[T](_: typedesc[T], width, scale: static int,
                           nested: static bool): LogicalType =
  when T is DecimalType:
    newLogicalType(duckdb_create_decimal_type(uint8(width), uint8(scale)))
  elif T is seq[byte]:
    newLogicalType(DuckType.Blob)
  elif T is seq:
    type Element = typeof(default(T)[0])
    newLogicalType(duckdb_create_list_type(
      logicalTypeForImpl(Element, width, scale, true).handle))
  elif T is Option:
    type Value = typeof(default(T).get())
    logicalTypeForImpl(Value, width, scale, nested)
  elif T is Table or T is OrderedTable:
    type Key = mapKeyType(T)
    type Value = mapValueType(T)
    newLogicalType(duckdb_create_map_type(
      logicalTypeForImpl(Key, 18, 3, true).handle,
      logicalTypeForImpl(Value, 18, 3, true).handle))
  elif T is enum:
    let labels = enumLabels[T]()
    var labelPointers = newSeq[cstring](labels.len)
    # Index `labels` instead of `for index, label in labels`: that loop copies
    # each label into the loop variable, and under --strings:sso a short
    # string's cstring then points into the variable, so every pointer reads
    # the last label.
    for index in 0 ..< labels.len:
      labelPointers[index] = labels[index].cstring
    newLogicalType(duckdb_create_enum_type(
      addr labelPointers[0], labels.len.idx_t))
  elif T is object:
    const kind = toDuckType(T)
    when kind == DuckType.Invalid:
      structLogicalTypeOf(T, nested)
    else:
      newLogicalType(kind)
  elif T is tuple:
    structLogicalTypeOf(T, nested)
  else:
    const kind = toDuckType(T)
    when kind == DuckType.Invalid:
      {.error: "logicalTypeFor: unsupported type " & $T.}
    else:
      newLogicalType(kind)

proc structLogicalTypeOf[T: object | tuple](_: typedesc[T],
                                            nested: static bool): LogicalType =
  ## A STRUCT logical type whose children mirror the fields of `T`.
  var value: T
  var childNames: seq[string]
  var childTypes: seq[LogicalType]
  for name, field in fieldPairs(value):
    when nested:
      rejectNestedColumnPragmas(field)
    let index = childNames.len
    when hasCustomPragma(field, sqlName):
      const memberName = stringPragmaArg(field, "sqlName")
      childNames.add(memberName)
    else:
      childNames.add(if name.len == 0: "field" & $index else: name)
    when hasCustomPragma(field, duckDecimal):
      const pragma = decimalPragmaArgs(field)
      validateDecimalPragma(typeof(field), pragma[0], pragma[1])
      childTypes.add(logicalTypeForImpl(
        typeof(field), pragma[0], pragma[1], true))
    else:
      childTypes.add(logicalTypeForImpl(typeof(field), 18, 3, true))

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

proc sqlTypeForImpl[T](_: typedesc[T], width, scale: static int,
                       nested: static bool): string

proc sqlTypeFor*[T](_: typedesc[T]): string =
  ## The DuckDB SQL type name for Nim type `T`, mirroring `logicalTypeFor`:
  ## e.g. `sqlTypeFor(seq[int32]) == "INTEGER[]"`, `sqlTypeFor(DecimalType) ==
  ## "DECIMAL(18,3)"` and `sqlTypeFor(Table[string, int32]) ==
  ## "MAP(VARCHAR, INTEGER)"`. A `duckDecimal(width, scale)` pragma on an
  ## object field selects that field's decimal precision, and `sqlName` selects
  ## the STRUCT member name. Raises `ValueError` for scalar kinds without an
  ## SQL name and fails at compile time for unsupported types or constraint
  ## pragmas on nested STRUCT fields.
  sqlTypeForImpl(T, 18, 3, false)

proc sqlStructFields[T](_: typedesc[T], nested: static bool): string =
  var value: T
  var fields: seq[string]
  for name, field in fieldPairs(value):
    when nested:
      rejectNestedColumnPragmas(field)
    let index = fields.len
    var fieldName: string
    when hasCustomPragma(field, sqlName):
      const pragmaName = stringPragmaArg(field, "sqlName")
      fieldName = pragmaName
    else:
      fieldName = if name.len == 0: "field" & $index else: name
    when hasCustomPragma(field, duckDecimal):
      const pragma = decimalPragmaArgs(field)
      validateDecimalPragma(typeof(field), pragma[0], pragma[1])
      fields.add(quoteIdent(fieldName) & " " &
        sqlTypeForImpl(typeof(field), pragma[0], pragma[1], true))
    else:
      fields.add(quoteIdent(fieldName) & " " &
        sqlTypeForImpl(typeof(field), 18, 3, true))
  fields.join(", ")

proc sqlStructType[T](_: typedesc[T], nested: static bool): string =
  "STRUCT(" & sqlStructFields(T, nested) & ")"

proc sqlTypeForImpl[T](_: typedesc[T], width, scale: static int,
                       nested: static bool): string =
  when T is DecimalType:
    "DECIMAL(" & $width & "," & $scale & ")"
  elif T is seq[byte]:
    "BLOB"
  elif T is seq:
    type Element = typeof(default(T)[0])
    sqlTypeForImpl(Element, width, scale, true) & "[]"
  elif T is Option:
    type Value = typeof(default(T).get())
    sqlTypeForImpl(Value, width, scale, nested)
  elif T is Table or T is OrderedTable:
    type Key = mapKeyType(T)
    type Value = mapValueType(T)
    "MAP(" & sqlTypeForImpl(Key, 18, 3, true) & ", " &
      sqlTypeForImpl(Value, 18, 3, true) & ")"
  elif T is enum:
    var labels: seq[string]
    for label in enumLabels[T]():
      labels.add("'" & label.replace("'", "''") & "'")
    "ENUM (" & labels.join(", ") & ")"
  elif T is object:
    const kind = toDuckType(T)
    when kind == DuckType.Invalid:
      sqlStructType(T, nested)
    else:
      sqlTypeName(kind)
  elif T is tuple:
    sqlStructType(T, nested)
  else:
    const kind = toDuckType(T)
    when kind == DuckType.Invalid:
      {.error: "sqlTypeFor: unsupported type " & $T.}
    else:
      sqlTypeName(kind)

# Table and named-type creation

proc tableColumnsDDL[T: object](_: typedesc[T]): string =
  ## Column definitions for `createTable`, including `sqlName` and constraint
  ## pragmas on top-level fields.
  type ColumnSpec = object
    name: string
    typeSql: string
    isPrimaryKey: bool
    isNotNull: bool
    isUnique: bool
    defaultSql: string
  var value: T
  var specs: seq[ColumnSpec]
  var primaryKeys: seq[string]
  for fieldName, field in fieldPairs(value):
    var spec = ColumnSpec(name: fieldName)
    when hasCustomPragma(field, sqlName):
      const pragmaName = stringPragmaArg(field, "sqlName")
      spec.name = pragmaName
    when hasCustomPragma(field, primaryKey):
      spec.isPrimaryKey = true
    when hasCustomPragma(field, notNull):
      spec.isNotNull = true
    when hasCustomPragma(field, unique):
      spec.isUnique = true
    when hasCustomPragma(field, sqlDefault):
      const defaultExpr = stringPragmaArg(field, "sqlDefault")
      spec.defaultSql = defaultExpr
    when hasCustomPragma(field, duckDecimal):
      const pragma = decimalPragmaArgs(field)
      validateDecimalPragma(typeof(field), pragma[0], pragma[1])
      spec.typeSql = sqlTypeForImpl(typeof(field), pragma[0], pragma[1], true)
    else:
      spec.typeSql = sqlTypeForImpl(typeof(field), 18, 3, true)
    if spec.isPrimaryKey:
      primaryKeys.add quoteIdent(spec.name)
    specs.add spec

  var definitions: seq[string]
  for spec in specs:
    var definition = quoteIdent(spec.name) & " " & spec.typeSql
    if spec.isPrimaryKey and primaryKeys.len == 1:
      definition.add " PRIMARY KEY"
    if spec.isNotNull:
      definition.add " NOT NULL"
    if spec.isUnique:
      definition.add " UNIQUE"
    if spec.defaultSql.len > 0:
      definition.add " DEFAULT " & spec.defaultSql
    definitions.add definition
  if primaryKeys.len > 1:
    definitions.add "PRIMARY KEY (" & primaryKeys.join(", ") & ")"
  definitions.join(", ")

proc createTable*[T: object](connection: Connection, tableName: string,
                             _: typedesc[T], orReplace = false,
                             ifNotExists = false) =
  ## Creates a table whose columns mirror the fields of object `T`. Field
  ## types use the same mapping as `sqlTypeFor`, including `DecimalType`
  ## (default `DECIMAL(18,3)` or the field's `duckDecimal` pragma) and
  ## `Table`/`OrderedTable` fields as `MAP`.
  ##
  ## Field pragmas shape the DDL: `sqlName("name")` renames the column,
  ## `primaryKey` makes a single column `PRIMARY KEY` or, on several fields, a
  ## composite `PRIMARY KEY (a, b)` in field order, `notNull` and `unique` add
  ## those column constraints, and `sqlDefault("expr")` adds `DEFAULT <expr>`
  ## (raw SQL text: trusted constants only).
  ##
  ## `orReplace = true` drops any existing table first
  ## (`CREATE OR REPLACE TABLE`); `ifNotExists = true` keeps an existing table
  ## (`CREATE TABLE IF NOT EXISTS`). Passing both raises `ValueError`.
  if orReplace and ifNotExists:
    raise newException(ValueError,
      "createTable: orReplace and ifNotExists cannot both be true")
  let statement =
    if orReplace: "CREATE OR REPLACE TABLE "
    elif ifNotExists: "CREATE TABLE IF NOT EXISTS "
    else: "CREATE TABLE "
  discard connection.execute(
    statement & quoteIdent(tableName) & " (" & tableColumnsDDL(T) & ")")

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
  ## for objects and tuples (member names honor `sqlName` field pragmas;
  ## constraint pragmas only apply to `createTable` and are ignored at the
  ## top level, rejected on nested STRUCT fields), an ENUM for Nim enums,
  ## `DECIMAL` for `DecimalType` (honoring `duckDecimal` field pragmas inside
  ## objects), or `MAP` for `Table`/`OrderedTable`. Returns the logical type
  ## of the created name (see `createdTypeLogicalType`).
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

# Connection-level existence checks

proc tableExists*(con: Connection, name: string, schema = "main"): bool =
  ## Whether a table named `name` exists in `schema` (default `"main"`) of
  ## `con`'s current database, matched case-insensitively. Runs a
  ## parameterized catalog query, so it works on any connection — unlike the
  ## `Catalog` overload, which is only valid inside a table-function bind
  ## callback.
  con.value(bool,
    "SELECT count(*) > 0 FROM duckdb_tables() " &
    "WHERE database_name = current_database() AND NOT internal " &
    "AND lower(schema_name) = lower($schema) " &
    "AND lower(table_name) = lower($name)",
    (schema: schema, name: name))

proc viewExists*(con: Connection, name: string, schema = "main"): bool =
  ## Whether a view named `name` exists in `schema` (default `"main"`) of
  ## `con`'s current database, matched case-insensitively. Runs a
  ## parameterized catalog query, so it works on any connection — unlike the
  ## `Catalog` overload, which is only valid inside a table-function bind
  ## callback.
  con.value(bool,
    "SELECT count(*) > 0 FROM duckdb_views() " &
    "WHERE database_name = current_database() AND NOT internal " &
    "AND lower(schema_name) = lower($schema) " &
    "AND lower(view_name) = lower($name)",
    (schema: schema, name: name))
