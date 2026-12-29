## Column-at-a-time typed decoding (`struct_mapping.decodeColumnsInto`) and
## `ColumnView.readCell`: results spanning several chunks, NULL handling,
## `Option`/`DateTime`/enum fields, missing optional columns, and reused
## destination sequences.
import std/[options, times]
import unittest2
import ../src/nimdrake

type
  Mood = enum happy, sad, curious

  Plain = object
    id: int64
    name: string
    value: float64

  Mixed = object
    id: int64
    day: DateTime
    stamp: DateTime
    mood: Mood
    score: Option[float64]
    note: Option[string]
    mood2: Option[Mood]

  WithMissing = object
    id: int64
    extra: Option[int64]

const Rows = 5000 # three chunks of at most 2048 rows

proc freshCon(): Connection =
  result = newDatabase().connect()
  result.execute("CREATE TYPE mood AS ENUM ('happy', 'sad', 'curious')")
  result.execute("""
    CREATE TABLE mixed AS
    SELECT i::BIGINT AS id,
           DATE '2024-01-01' + (i % 365)::INTEGER AS day,
           TIMESTAMP '2024-01-01 00:00:00' + to_seconds(i) AS stamp,
           (['happy', 'sad', 'curious'])[(i % 3) + 1]::mood AS mood,
           CASE WHEN i % 7 = 0 THEN NULL ELSE i * 0.5 END::DOUBLE AS score,
           CASE WHEN i % 5 = 0 THEN NULL ELSE 'n' || i END AS note,
           CASE WHEN i % 4 = 0 THEN NULL
                ELSE (['happy', 'sad', 'curious'])[(i % 3) + 1]::mood END AS mood2
    FROM range(""" & $Rows & ") t(i)")

proc checkMixed(rows: seq[Mixed]) =
  check rows.len == Rows
  for i, r in rows:
    check r.id == i.int64
    check r.day == dateTime(2024, mJan, 1, zone = utc()) + (i mod 365).days
    check r.stamp == dateTime(2024, mJan, 1, zone = utc()) + i.seconds
    check r.mood == Mood(i mod 3)
    if i mod 7 == 0: check r.score.isNone
    else: check r.score == some(i.float64 * 0.5)
    if i mod 5 == 0: check r.note.isNone
    else: check r.note == some("n" & $i)
    if i mod 4 == 0: check r.mood2.isNone
    else: check r.mood2 == some(Mood(i mod 3))

suite "Column-at-a-time typed decoding":
  test "scalar fields across several chunks":
    let con = freshCon()
    let rows = con.all(Plain,
      "SELECT i::BIGINT AS id, 'n' || i AS name, (i * 0.5)::DOUBLE AS value " &
      "FROM range(" & $Rows & ") t(i)")
    check rows.len == Rows
    for i, r in rows:
      check r.id == i.int64
      check r.name == "n" & $i
      check r.value == i.float64 * 0.5

  test "DateTime, enum and Option fields with NULLs across chunks":
    let con = freshCon()
    checkMixed(con.all(Mixed, "SELECT * FROM mixed ORDER BY id"))

  test "streaming toSeq decodes every chunk at its offset":
    let con = freshCon()
    let stmt = con.newStatement("SELECT * FROM mixed ORDER BY id")
    checkMixed(con.executeStreaming(stmt).toSeq(Mixed))

  test "a NULL in a non-optional field raises ValueError":
    let con = freshCon()
    expect ValueError:
      discard con.all(Plain,
        "SELECT CASE WHEN i = 3000 THEN NULL ELSE i END::BIGINT AS id, " &
        "'x' AS name, 1.0::DOUBLE AS value FROM range(" & $Rows & ") t(i)")
    expect ValueError:
      discard con.all(Mixed,
        "SELECT id, CASE WHEN id = 2500 THEN NULL ELSE day END AS day, " &
        "stamp, mood, score, note, mood2 FROM mixed")

  test "a missing optional column is none in every row":
    let con = freshCon()
    let rows = con.all(WithMissing,
      "SELECT i::BIGINT AS id FROM range(" & $Rows & ") t(i)")
    check rows.len == Rows
    for i, r in rows:
      check r.id == i.int64
      check r.extra.isNone

  test "toSeqInto replaces every field of a reused sequence":
    let con = freshCon()
    var rows = newSeq[Mixed](Rows + 10)
    for r in rows.mitems:
      r = Mixed(id: -1, day: now().utc, stamp: now().utc, mood: curious,
        score: some(-1.0), note: some("stale"), mood2: some(sad))
    con.execute("SELECT * FROM mixed ORDER BY id").toSeqInto(rows)
    checkMixed(rows)

suite "ColumnView.readCell":
  test "reads like bindAs(kt)[i] and checks the kind":
    let con = freshCon()
    let res = con.execute(
      "SELECT 7::BIGINT AS a, 'seven' AS b, NULL::BIGINT AS c")
    for chunk in res.chunks:
      check chunk.vector(0).readCell(DuckType.BigInt, 0) == 7
      check chunk.vector(1).readCell(DuckType.Varchar, 0) == "seven"
      check chunk.vector(2).readCell(DuckType.BigInt, 0) == 0 # NULL -> default
      expect ValueError:
        discard chunk.vector(0).readCell(DuckType.Varchar, 0)
