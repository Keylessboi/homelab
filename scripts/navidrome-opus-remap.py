#!/usr/bin/env python3
"""navidrome-opus-remap: move plays, ratings, stars, playlists, queues, bookmarks and shares from the
old lossless media_file rows of Navidrome onto the new .opus rows (docs/music-cutover.md, step "remap").

Run with Navidrome STOPPED, after Navidrome scanned the Opus library once (the new rows exist, the old
rows are flagged missing), as a user that can write the database:

  sudo python3 scripts/navidrome-opus-remap.py /srv/apps/navidrome/data/navidrome.db            # dry run
  sudo python3 scripts/navidrome-opus-remap.py /srv/apps/navidrome/data/navidrome.db --apply   # backs up first

Pairing: an old row and a new row are the same track when their paths are equal without the extension
(`Artist/Album/01 - Song.flac` <-> `Artist/Album/01 - Song.opus`, or `.../01 - Song.m4a.opus` when two
files shared a name). Rows whose id did not change (Navidrome derives ids from tags, so most keep theirs)
need nothing. Albums and artists whose ids changed with their tracks get their annotations moved too.
The old rows are deleted (cascade removes their tags and artist links); orphan albums/artists are
garbage-collected by Navidrome's next scan. Idempotent: a second run finds nothing to do.
"""
import argparse
import os
import shutil
import sqlite3
import sys
import time

OLD_EXTS = {"flac", "m4a", "mp4", "wav", "wave", "ape", "wv", "aif", "aiff", "aifc", "tta", "wma", "w64"}


def split_ext(p):
    base, dot, ext = p.rpartition(".")
    return (base, ext.lower()) if dot and "/" not in ext else (p, "")


def merge_annotation(db, item_type, old, new):
    rows = db.execute("select user_id, play_count, play_date, rating, starred, starred_at, rated_at from annotation "
                      "where item_type=? and item_id=?", (item_type, old)).fetchall()
    n = 0
    for u, pc, pd, rt, st, sa, ra in rows:
        cur = db.execute("select play_count, play_date, rating, starred, starred_at, rated_at from annotation "
                         "where item_type=? and item_id=? and user_id=?", (item_type, new, u)).fetchone()
        if cur is None:
            db.execute("update annotation set item_id=? where user_id=? and item_type=? and item_id=?", (new, u, item_type, old))
        else:
            cpc, cpd, crt, cst, csa, cra = cur
            db.execute("update annotation set play_count=?, play_date=?, rating=?, starred=?, starred_at=?, rated_at=? "
                       "where user_id=? and item_type=? and item_id=?",
                       ((pc or 0) + (cpc or 0), max([x for x in (pd, cpd) if x] or [None], key=str),
                        max(rt or 0, crt or 0), 1 if (st or cst) else 0, sa or csa, ra or cra, u, item_type, new))
            db.execute("delete from annotation where user_id=? and item_type=? and item_id=?", (u, item_type, old))
        n += 1
    return n


def replace_tokens(db, table, col, where, mapping, key):
    """Comma separated id lists (playqueue.items, share.resource_ids)."""
    n = 0
    for rid, val in db.execute("select %s, %s from %s where %s" % (key, col, table, where)).fetchall():
        if not val:
            continue
        parts = val.split(",")
        new = [mapping.get(x, x) for x in parts]
        if new != parts:
            db.execute("update %s set %s=? where %s=?" % (table, col, key), (",".join(new), rid))
            n += 1
    return n


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("db")
    ap.add_argument("--apply", action="store_true", help="write the changes (default: dry run, rolled back)")
    ap.add_argument("--no-backup", action="store_true")
    a = ap.parse_args()
    if a.apply and not a.no_backup:
        bk = "%s.bak-before-opus-remap-%s" % (a.db, time.strftime("%Y%m%d-%H%M%S"))
        shutil.copy2(a.db, bk)
        print("backup: " + bk)
    db = sqlite3.connect(a.db)
    db.execute("pragma foreign_keys=on")
    db.execute("begin")

    rows = db.execute("select id, path, album_id, artist_id, album_artist_id, missing from media_file").fetchall()
    old, new = {}, {}
    for i, p, al, ar, aar, miss in rows:
        base, ext = split_ext(p)
        if ext == "opus":
            new.setdefault(base, []).append((i, al, ar, aar, p))
        elif ext in OLD_EXTS and miss:        # only rows whose file is gone (a copied lossy .m4a is still there)
            old.setdefault(base, []).append((i, al, ar, aar, p))
            old.setdefault(p, []).append((i, al, ar, aar, p))      # "x.m4a.opus" collision names
    pairs, seen = [], set()
    for base, ns in new.items():
        for n in ns:
            for o in old.get(base, []):          # several old rows (a.flac + a.m4a rows of one stem) -> same new row
                if o[0] != n[0] and o[0] not in seen:
                    seen.add(o[0])
                    pairs.append((o, n))
    ids = {o[0]: n[0] for o, n in pairs}
    print("old/new pairs with different ids: %d (missing lossless rows %d, .opus rows %d)" % (len(pairs), len({r[0] for v in old.values() for r in v}), sum(len(v) for v in new.values())))

    counts = dict(annotation=0, playlist_tracks=0, scrobbles=0, scrobble_buffer=0, bookmark=0, playqueue=0, share=0,
                  album_annotation=0, artist_annotation=0)
    albums, artists = {}, {}
    for o, n in pairs:
        oid, nid = o[0], n[0]
        counts["annotation"] += merge_annotation(db, "media_file", oid, nid)
        counts["playlist_tracks"] += db.execute("update playlist_tracks set media_file_id=? where media_file_id=?", (nid, oid)).rowcount
        counts["scrobbles"] += db.execute("update scrobbles set media_file_id=? where media_file_id=?", (nid, oid)).rowcount
        counts["scrobble_buffer"] += db.execute("update or ignore scrobble_buffer set media_file_id=? where media_file_id=?", (nid, oid)).rowcount
        counts["bookmark"] += db.execute("update or ignore bookmark set item_id=? where item_id=? and item_type='media_file'", (nid, oid)).rowcount
        db.execute("delete from bookmark where item_id=? and item_type='media_file'", (oid,))
        if o[1] != n[1]:
            albums.setdefault(o[1], {}).setdefault(n[1], 0)
            albums[o[1]][n[1]] += 1
        for k in (2, 3):
            if o[k] and n[k] and o[k] != n[k]:
                artists.setdefault(o[k], {}).setdefault(n[k], 0)
                artists[o[k]][n[k]] += 1
    counts["playqueue"] = replace_tokens(db, "playqueue", "items", "1", ids, "id") if ids else 0
    counts["share"] = replace_tokens(db, "share", "resource_ids", "resource_type='media_file'", ids, "id") if ids else 0
    for typ, m, key in (("album", albums, "album_annotation"), ("artist", artists, "artist_annotation")):
        for oid, targets in m.items():
            nid = max(targets, key=targets.get)
            counts[key] += merge_annotation(db, typ, oid, nid)
    for o, n in pairs:
        db.execute("delete from media_file where id=?", (o[0],))
    # playlist totals follow their tracks
    if pairs:
        db.execute("""update playlist set
            song_count=(select count(*) from playlist_tracks pt join media_file m on m.id=pt.media_file_id where pt.playlist_id=playlist.id),
            duration=coalesce((select sum(m.duration) from playlist_tracks pt join media_file m on m.id=pt.media_file_id where pt.playlist_id=playlist.id),0),
            size=coalesce((select sum(m.size) from playlist_tracks pt join media_file m on m.id=pt.media_file_id where pt.playlist_id=playlist.id),0)""")
    dangling = db.execute("select count(*) from playlist_tracks where media_file_id not in (select id from media_file)").fetchone()[0]
    print("moved:", ", ".join("%s=%d" % kv for kv in counts.items()))
    print("old rows deleted: %d; playlist entries pointing at no track: %d" % (len(pairs), dangling))
    left = db.execute("select count(*) from media_file where missing=1").fetchone()[0]
    print("rows still flagged missing (no .opus counterpart, left for Navidrome's purge): %d" % left)
    if a.apply:
        db.execute("commit")
        print("applied")
    else:
        db.execute("rollback")
        print("dry run: nothing written (use --apply)")


main()
