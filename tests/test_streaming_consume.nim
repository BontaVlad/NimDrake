import unittest2
import ../src/nimdrake

type
  Row = object
    x: int64

proc newStream(con: Connection): QResult[Streaming] =
  con.executeStreaming(con.newStatement("SELECT 7::BIGINT AS x"))

let con = newDatabase().connect()

# Module-scope named streaming results are globals, so Nim never implicitly
# moves them; consuming APIs must accept an lvalue and move explicitly.
var gMaterialize = newStream(con)
let globalMaterialized = gMaterialize.materialize()

var gInitTable = newStream(con)
let globalTable = initTable(gInitTable)

var gToSeqInto = newStream(con)
var globalSeqInto: seq[Row]
toSeqInto(gToSeqInto, globalSeqInto)

var gToSeq = newStream(con)
let globalSeq = toSeq(gToSeq, Row)

var gRegister = newStream(con)
con.register(gRegister, name = "streaming_from_global")

# Separate connection: the extracted handle stays open until the global is
# destroyed at program exit.
let takeCon = newDatabase().connect()
var gTakeHandle = newStream(takeCon)
let handleFromGlobal = takeHandle(gTakeHandle)

suite "consuming named streaming results":
  test "module-scope globals are consumed by materialize and the other APIs":
    check globalMaterialized.len == 1
    for chunk in globalMaterialized:
      check chunk.bindAs(0, DuckType.BigInt)[0] == 7
    check globalTable.len == 1
    check globalTable.bindAs(0, DuckType.BigInt)[0] == 7
    check globalSeqInto.len == 1
    check globalSeqInto[0].x == 7
    check globalSeq.len == 1
    check globalSeq[0].x == 7
    let r = con.execute("SELECT x FROM streaming_from_global")
    var x = 0'i64
    for chunk in r:
      x = chunk.bindAs(0, DuckType.BigInt)[0]
    check x == 7
    check not handleFromGlobal.raw.internal_data.isNil
    check gTakeHandle.handle.raw.internal_data.isNil

  test "temporaries, local vars, and local lets still work":
    check newStream(con).materialize().len == 1
    check initTable(newStream(con)).len == 1
    check toSeq(newStream(con), Row)[0].x == 7

    var localVar = newStream(con)
    check localVar.materialize().len == 1

    let localLet = newStream(con)
    check localLet.materialize().len == 1

    let localLetTable = newStream(con)
    check initTable(localLetTable).len == 1

    var localInto = newStream(con)
    var dst: seq[Row]
    toSeqInto(localInto, dst)
    check dst.len == 1 and dst[0].x == 7

    let localSeq = newStream(con)
    check toSeq(localSeq, Row)[0].x == 7

    let localReg = newStream(con)
    con.register(localReg, name = "streaming_from_local")
    check con.execute("SELECT x FROM streaming_from_local").len == 1
