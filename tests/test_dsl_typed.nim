import std/options
import unittest2
import ../src/nimdrake
import nimdrake/dsl/queries

type
  Article = object
    id: int32
    title: string
    views: Option[int32]

proc freshCon(): Connection =
  result = newDatabase().connect()
  result.execute("CREATE TABLE article (id INTEGER, title VARCHAR, views INTEGER)")
  result.execute("""
    INSERT INTO article VALUES
      (1, 'Intro', 10),
      (2, 'Deep dive', NULL),
      (3, 'Intro II', 30)
  """)

test "typed query returns seq[T]":
  let con = freshCon()
  let rows = query(con, Article):
    select article(id, title, views)
    orderby id
  check rows.len == 3
  check rows[0].id == 1
  check rows[0].title == "Intro"
  check rows[0].views == some(10'i32)
  check rows[1].id == 2
  check rows[1].title == "Deep dive"
  check rows[1].views.isNone
  check rows[2].id == 3
  check rows[2].views == some(30'i32)

test "typed query supports bound parameters and where":
  let con = freshCon()
  let minViews = 5
  let rows = query(con, Article):
    select article(id, title, views)
    where views >= ?minViews
    orderby desc(views)
  check rows.len == 2
  check rows[0].id == 3
  check rows[1].id == 1

test "untyped query(con) still returns QResult[Materialized]":
  let con = freshCon()
  let raw: QResult[Materialized] = query(con):
    select article(id, title)
    orderby id
  check raw.len == 3
  let rows = raw.toSeq(Article)
  check rows.len == 3
  check rows[0].title == "Intro"
  check rows[2].title == "Intro II"
