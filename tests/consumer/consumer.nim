# Smoke test for an installed NimDrake: build a query and read typed columns.
import nimdrake

let con = newDatabase().connect()
let res = con.execute("SELECT i FROM range(3) AS t(i) ORDER BY i")
var seen: seq[int64]
for chunk in res:
  seen.add chunk.bindAs(0, DuckType.BigInt).toSeq
doAssert seen == @[0'i64, 1, 2], $seen
echo "consumer ok"
