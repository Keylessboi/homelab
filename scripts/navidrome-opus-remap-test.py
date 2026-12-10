#!/usr/bin/env python3
"""Fabricate the post-scan state on a COPY of navidrome.db, run navidrome-opus-remap.py and check the result.
  python3 scripts/navidrome-opus-remap-test.py /tmp/navidrome-copy.db      (never point it at the live db)"""
import os
import shutil
import sqlite3
import subprocess
import sys

db_path = sys.argv[1]
here = os.path.dirname(os.path.abspath(__file__))
c = sqlite3.connect(db_path)
c.execute("pragma foreign_keys=on")
cols = [r[1] for r in c.execute("pragma table_info(media_file)")]
# tracks that carry annotations or playlist entries, plus a sample of others
ann = [r[0] for r in c.execute("select item_id from annotation where item_type='media_file' and item_id in (select id from media_file where suffix in ('flac','m4a')) limit 700")]
pl = [r[0] for r in c.execute("select distinct media_file_id from playlist_tracks where media_file_id in (select id from media_file where suffix in ('flac','m4a')) limit 50")]
ids = list(dict.fromkeys(ann + pl))
n = 0
for i in ids:
    row = dict(zip(cols, c.execute("select * from media_file where id=?", (i,)).fetchone()))
    base = row["path"].rsplit(".", 1)[0]
    row["id"] = "NEW" + i[:19]
    row["pid"] = row["id"]
    row["path"] = base + ".opus"
    row["suffix"] = "opus"
    row["codec"] = "Opus"
    row["size"] = row["size"] // 4
    c.execute("insert into media_file (%s) values (%s)" % (",".join(cols), ",".join("?" * len(cols))), [row[k] for k in cols])
    c.execute("update media_file set missing=1 where id=?", (i,))
    n += 1
# one old track whose new row already has an annotation (merge), one playqueue and one share referencing old ids
a1 = ann[0]
c.execute("update annotation set play_count=3 where item_id=? and item_type='media_file'", (a1,))
u = c.execute("select user_id from annotation where item_id=?", (a1,)).fetchone()[0]
c.execute("insert or replace into annotation (user_id,item_id,item_type,play_count,rating,starred) values (?,?,?,?,?,?)", (u, "NEW" + a1[:19], "media_file", 2, 5, 0))
c.execute("insert into share (id,resource_ids,user_id,resource_type) values ('t1',?,?, 'media_file')", (",".join(ids[:3]), u))
c.execute("update playqueue set items=? where rowid=(select min(rowid) from playqueue)", (",".join(ids[:5]) + ",untouched",))
c.commit()
before = dict(
    ann=c.execute("select count(*) from annotation where item_type='media_file' and item_id in (%s)" % ",".join("'%s'" % i for i in ids)).fetchone()[0],
    pl=c.execute("select count(*) from playlist_tracks").fetchone()[0],
    plold=c.execute("select count(*) from playlist_tracks where media_file_id in (%s)" % ",".join("'%s'" % i for i in pl)).fetchone()[0] if pl else 0)
print("fabricated %d new rows; before: %s" % (n, before))
c.close()
r = subprocess.run([sys.executable, os.path.join(here, "navidrome-opus-remap.py"), db_path, "--apply", "--no-backup"], capture_output=True, text=True)
print(r.stdout, r.stderr)
c = sqlite3.connect(db_path)
ok = True
def check(name, cond):
    global ok
    ok &= bool(cond)
    print(("PASS " if cond else "FAIL ") + name)
oldleft = c.execute("select count(*) from media_file where id in (%s)" % ",".join("'%s'" % i for i in ids)).fetchone()[0]
check("old rows deleted", oldleft == 0)
newann = c.execute("select count(*) from annotation where item_type='media_file' and item_id like 'NEW%'").fetchone()[0]
check("annotations moved onto new ids (%d, was %d)" % (newann, before["ann"]), before["ann"] - 3 <= newann <= before["ann"])   # a few merge: several old rows of one stem -> one new row
check("no annotation left on old ids", c.execute("select count(*) from annotation where item_type='media_file' and item_id in (%s)" % ",".join("'%s'" % i for i in ids)).fetchone()[0] == 0)
check("playlist_tracks count unchanged", c.execute("select count(*) from playlist_tracks").fetchone()[0] == before["pl"])
check("playlist entries point at new ids", c.execute("select count(*) from playlist_tracks where media_file_id like 'NEW%'").fetchone()[0] == before["plold"])
m = c.execute("select play_count, rating from annotation where item_id=? and item_type='media_file'", ("NEW" + a1[:19],)).fetchone()
check("merged annotation play_count=5 rating=5 (%s)" % (m,), m == (5, 5))
check("share ids remapped", c.execute("select resource_ids from share where id='t1'").fetchone()[0].startswith("NEW"))
check("playqueue remapped, foreign id untouched", "untouched" in (c.execute("select items from playqueue where items like '%untouched'").fetchone() or [""])[0] and "NEW" in c.execute("select items from playqueue where items like '%untouched'").fetchone()[0])
r2 = subprocess.run([sys.executable, os.path.join(here, "navidrome-opus-remap.py"), db_path], capture_output=True, text=True)
check("second run finds nothing (idempotent)", "pairs with different ids: 0" in r2.stdout)
check("integrity", c.execute("pragma integrity_check").fetchone()[0] == "ok" and not c.execute("pragma foreign_key_check").fetchall())
sys.exit(0 if ok else 1)
