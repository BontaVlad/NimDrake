## Field pragmas for SQL naming and table constraints.
##
## This leaf module defines the `sqlName`, `duckDecimal`, `primaryKey`,
## `notNull`, `unique` and `sqlDefault` field pragmas together with the
## compile-time helpers that read them, and `fieldColumnNames`. It imports no
## NimDrake module, so `query`, `ddl` and `struct_mapping` can all share it
## without import cycles. `ddl` re-exports the pragmas and `nimdrake` exports
## the module.

import std/macros

template duckDecimal*(width, scale: static int) {.pragma.}
  ## Sets the DuckDB `DECIMAL(width, scale)` precision for a `DecimalType`
  ## field, directly or inside `Option`/`seq` wrappers. `width` must be in
  ## 1..38 and `scale` in 0..width; both are checked at compile time.

template sqlName*(name: static string) {.pragma.}
  ## Names the SQL column (for `createTable`) or nested STRUCT member (for
  ## `STRUCT` types) `name` instead of the Nim field name. Struct mapping
  ## (`toSeq`, `rows`, ...) and `appendRows` match by this name, with the usual
  ## case-insensitive fallback. Works at any level; `name` must be non-empty.

template primaryKey* {.pragma.}
  ## Marks a top-level `createTable` column as part of the primary key. A
  ## single marked field gets a column-level `PRIMARY KEY`; several marked
  ## fields become a `PRIMARY KEY (a, b)` table constraint in field order.
  ## Not valid on nested STRUCT fields.

template notNull* {.pragma.}
  ## Adds `NOT NULL` to a top-level `createTable` column. Not valid on nested
  ## STRUCT fields.

template unique* {.pragma.}
  ## Adds `UNIQUE` to a top-level `createTable` column. Not valid on nested
  ## STRUCT fields.

template sqlDefault*(expr: static string) {.pragma.}
  ## Adds `DEFAULT <expr>` to a top-level `createTable` column. `expr` is
  ## spliced into the DDL verbatim as a SQL expression (e.g.
  ## `"current_timestamp"`): pass only trusted constant text, never user
  ## input. With `appendRows`, declare the field `Option[T]`: `none` then
  ## appends the column DEFAULT and `some(v)` writes `v`; a non-`Option` field
  ## always writes its value. Not valid on nested STRUCT fields.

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
  of nnkObjectTy, nnkRefTy, nnkRecList, nnkRecCase, nnkRecWhen, nnkOfBranch,
      nnkElifBranch, nnkElse:
    for child in node:
      result = findFieldPragmaInObject(child, fieldName)
      if result != nil:
        return
  else:
    discard

macro decimalPragmaArgs*(field: typed): untyped =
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

macro stringPragmaArg*(field: typed, pragmaName: static string): untyped =
  ## Expands to the string literal argument of the field's `pragmaName`
  ## pragma (e.g. `sqlName` or `sqlDefault`).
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
    error("pragma " & pragmaName & " not found for field " & field.repr, field)
  for p in pragmas:
    if p.kind in {nnkCall, nnkCommand} and p.len >= 2 and
        p[0].eqIdent(pragmaName):
      if p[1].kind == nnkStrLit and p[1].strVal.len == 0:
        error(pragmaName & " requires a non-empty string", p[1])
      return p[1]
  error("pragma " & pragmaName & " not found for field " & field.repr, field)

template rejectNestedColumnPragmas*(field: untyped) =
  ## Compile-time check: constraint pragmas are meaningless inside a STRUCT.
  when hasCustomPragma(field, primaryKey):
    {.error: "primaryKey pragma is only valid on top-level createTable columns".}
  when hasCustomPragma(field, notNull):
    {.error: "notNull pragma is only valid on top-level createTable columns".}
  when hasCustomPragma(field, unique):
    {.error: "unique pragma is only valid on top-level createTable columns".}
  when hasCustomPragma(field, sqlDefault):
    {.error: "sqlDefault pragma is only valid on top-level createTable columns".}

proc fieldColumnNames*[T: object | tuple](_: typedesc[T]): seq[string] =
  ## The SQL column names of the fields of `T`, in declaration order: the
  ## `sqlName` pragma value when present, otherwise the Nim field name. Works
  ## at compile time (e.g. `const names = fieldColumnNames(T)`). Used by
  ## `appendRows` to match table columns when fields are renamed with
  ## `sqlName`; tuples are matched positionally and keep their tuple names.
  var probe: T
  for name, field in fieldPairs(probe):
    when hasCustomPragma(field, sqlName):
      const pragmaName = stringPragmaArg(field, "sqlName")
      result.add pragmaName
    else:
      result.add name
