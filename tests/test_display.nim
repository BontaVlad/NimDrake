import unittest2
import std/strutils
import ../src/[database, query, qresult, types, nested, display]

# DuckDB infinity for these types is beyond what std/times can represent with
# a 32-bit `int`; decoding them raises ValueError there (see codec.nim).
# -infinity of TIMESTAMP_S decodes to an uninitialized DateTime everywhere and
# formats fine.
const notRepresentableOn32Bit = [
  "'infinity'::DATE", "'-infinity'::DATE",
  "'infinity'::TIMESTAMP_S",
  "'infinity'::TIMESTAMP_MS", "'-infinity'::TIMESTAMP_MS",
]

suite "Temporal — $ matches DuckDB VARCHAR":
  test "all temporal kinds format like DuckDB under UTC":
    let con = newDatabase().connect()
    discard con.execute("SET TimeZone='UTC'")
    let exprs = [
      "DATE '2024-01-15'",
      "DATE '1969-12-31'",
      "DATE '0001-01-01'",
      "DATE '0001-01-01' - INTERVAL 1 YEAR",
      "DATE '0001-01-01' - INTERVAL 2 YEAR",
      "'infinity'::DATE",
      "'-infinity'::DATE",
      "TIME '10:30:00'",
      "TIME '10:30:00.5'",
      "TIME '10:30:00.123456'",
      "TIMETZ '10:30:00+02'",
      "TIMETZ '10:30:00.5-05:30'",
      "TIMETZ '10:30:00+05:45'",
      "TIMESTAMP '2024-01-15 10:30:00'",
      "TIMESTAMP '2024-01-15 10:30:00.5'",
      "TIMESTAMP '2024-01-15 10:30:00.123456'",
      "TIMESTAMP '1969-12-31 23:59:59.5'",
      "TIMESTAMP '0001-01-01' - INTERVAL 1 YEAR",
      "'infinity'::TIMESTAMP",
      "'-infinity'::TIMESTAMP",
      "TIMESTAMP_S '2024-01-15 10:30:00'",
      "TIMESTAMP_S '1969-12-31 23:59:59'",
      "'infinity'::TIMESTAMP_S",
      "'-infinity'::TIMESTAMP_S",
      "TIMESTAMP_MS '2024-01-15 10:30:00.12'",
      "TIMESTAMP_MS '1969-12-31 23:59:59.999'",
      "'infinity'::TIMESTAMP_MS",
      "'-infinity'::TIMESTAMP_MS",
      "TIMESTAMP_NS '2024-01-15 10:30:00.123456789'",
      "TIMESTAMP_NS '1969-12-31 23:59:59.999999999'",
      "'infinity'::TIMESTAMP_NS",
      "'-infinity'::TIMESTAMP_NS",
      "TIMESTAMPTZ '2024-01-15 10:30:00+00'",
      "TIMESTAMPTZ '2024-01-15 10:30:00.5+02'",
      "TIMESTAMPTZ '1969-12-31 23:59:59.5+00'",
      "'infinity'::TIMESTAMPTZ",
      "'-infinity'::TIMESTAMPTZ",
      "INTERVAL 2 DAY",
      "INTERVAL '1 year 2 months 3 days 04:05:06'",
      "INTERVAL '0 seconds'",
      "INTERVAL '-1 year -2 months -3 days -04:05:06.5'",
      "INTERVAL '1 year 2 months 3 days -04:05:06'",
      "INTERVAL '90 minutes'",
      "INTERVAL '1 microsecond'",
    ]
    for expr in exprs:
      when sizeof(int) == 4:
        if expr in notRepresentableOn32Bit: continue
      let r = con.execute(
        "SELECT " & expr & " AS v, (" & expr & ")::VARCHAR AS s")
      for chunk in r:
        let got = $chunk.vector(0).toNimValue(0)
        let want = chunk.vector(1).bindAs(DuckType.Varchar)[0]
        check got == want

  test "infinity DATE / TIMESTAMP_S / TIMESTAMP_MS raise ValueError on 32-bit":
    when sizeof(int) == 4:
      let con = newDatabase().connect()
      for expr in notRepresentableOn32Bit:
        for chunk in con.execute("SELECT " & expr & " AS v"):
          expect ValueError:
            discard chunk.vector(0).toNimValue(0)
    else:
      skip()  # 64-bit targets decode them (covered by the test above)

  test "nested temporal scalar formatting":
    let con = newDatabase().connect()
    discard con.execute("SET TimeZone='UTC'")
    let r = con.execute("""
      SELECT [DATE '2024-01-15', DATE '2024-01-16'] AS ds,
             {'t': TIME '10:30:00'} AS s
    """)
    for chunk in r:
      check $chunk.vector(0).toNimValue(0) == "[2024-01-15, 2024-01-16]"
      check $chunk.vector(1).toNimValue(0) == "{'t': 10:30:00}"

suite "Display — QResult preview":
  test "renders nested and temporal cells":
    let con = newDatabase().connect()
    let r = con.execute("""
      SELECT [1, 2, 3] AS xs,
             {'a': 1, 'b': 'x'} AS s,
             DATE '2024-01-15' AS d,
             TIME '10:30:00' AS t,
             [1, NULL, 3] AS with_null
    """)
    let table = $r
    check "[1, 2, 3]" in table
    check "{'a': 1, 'b': x}" in table
    check "2024-01-15" in table
    check "10:30:00" in table
    check "[1, NULL, 3]" in table

  test "clips long nested values with ellipsis":
    let con = newDatabase().connect()
    let r = con.execute("""
      SELECT [1000, 2000, 3000, 4000, 5000, 6000, 7000, 8000, 9000,
              10000, 11000] AS xs
    """)
    let table = $r
    check "..." in table
    check "[1000, 2000, 3000" in table
