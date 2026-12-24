import std/[options, tables]
import unittest2
import ../src/[nimdrake, seq_source]

type
  Hue = enum
    red = 1
    green = 5
    blue = 9

  Level = enum
    lowLevel = 1
    midLevel = 2
    highLevel = 3

  Signal = enum
    sigOff = "OFF"
    sigOn = "ON"
    sigBlink = "BLINK"

  EnumRow = object
    id: int64
    hue: Hue
    level: Level
    signal: Signal
    maybeHue: Option[Hue]

proc sampleRows(): seq[EnumRow] =
  @[
    EnumRow(id: 1, hue: red, level: lowLevel, signal: sigOff,
      maybeHue: some(green)),
    EnumRow(id: 2, hue: blue, level: highLevel, signal: sigBlink,
      maybeHue: none(Hue)),
    EnumRow(id: 3, hue: green, level: midLevel, signal: sigOn,
      maybeHue: some(blue)),
  ]

test "sqlTypeFor lists enum labels in ordinal order":
  check sqlTypeFor(Hue) == "ENUM ('red', 'green', 'blue')"
  check sqlTypeFor(Level) == "ENUM ('lowLevel', 'midLevel', 'highLevel')"
  check sqlTypeFor(Signal) == "ENUM ('OFF', 'ON', 'BLINK')"
  check sqlTypeFor(Option[Hue]) == "ENUM ('red', 'green', 'blue')"
  check logicalTypeFor(Hue).toDuckType == DuckType.Enum

test "createTable + appendRows keep gap, offset and custom enum labels":
  let con = newDatabase().connect()
  con.createTable("enum_rows", EnumRow)
  let rows = sampleRows()
  con.appendRows("enum_rows", rows)

  var stored: seq[(string, string, string, string)] = @[]
  for chunk in con.execute("""
    SELECT hue::VARCHAR, level::VARCHAR, signal::VARCHAR,
           coalesce(maybeHue::VARCHAR, '<null>')
    FROM enum_rows ORDER BY id
  """):
    let hue = chunk.bindAs(0, DuckType.Varchar)
    let level = chunk.bindAs(1, DuckType.Varchar)
    let signal = chunk.bindAs(2, DuckType.Varchar)
    let maybeHue = chunk.bindAs(3, DuckType.Varchar)
    for i in 0 ..< chunk.len:
      stored.add((hue[i], level[i], signal[i], maybeHue[i]))
  check stored == @[
    ("red", "lowLevel", "OFF", "green"),
    ("blue", "highLevel", "BLINK", "<null>"),
    ("green", "midLevel", "ON", "blue"),
  ]

  let back = con.execute("SELECT * FROM enum_rows ORDER BY id").toSeq(EnumRow)
  check back == rows

test "register(seq) scans gap, offset and custom enum labels":
  let con = newDatabase().connect()
  let rows = sampleRows()
  con.register(rows, name = "enum_src")

  var filtered: seq[int64] = @[]
  for chunk in con.execute("""
    SELECT id FROM enum_src
    WHERE hue = 'green' AND level = 'midLevel' AND signal = 'ON'
  """):
    let ids = chunk.bindAs(0, DuckType.BigInt)
    for i in 0 ..< chunk.len:
      filtered.add ids[i]
  check filtered == @[3'i64]

  var nulls: seq[int64] = @[]
  for chunk in con.execute("""
    SELECT id FROM enum_src WHERE maybeHue IS NULL ORDER BY id
  """):
    let ids = chunk.bindAs(0, DuckType.BigInt)
    for i in 0 ..< chunk.len:
      nulls.add ids[i]
  check nulls == @[2'i64]

  let back = con.execute("SELECT * FROM enum_src ORDER BY id").toSeq(EnumRow)
  check back == rows
