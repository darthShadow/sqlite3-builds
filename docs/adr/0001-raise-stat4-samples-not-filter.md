# Raise the STAT4 Sample Count to 64 in Every Target; Do Not Filter STAT4 Rows

Status: accepted
Date: 2026-12-06

Every build target (static CLI, generic library, Plex library) compiles with
`-DSQLITE_STAT4_SAMPLES=64`. SQLite's default is 24 samples per index.

Why: an Emby all-type, library-scoped search picks a bad plan because
`AncestorIds2` carries too few samples to rank its heavy ancestors. With the
statistics written at 24 samples the shape does not finish (aborted at 300 s).
With 48 samples it takes 0.098-0.108 s, and with 64 samples 0.0937-0.1785 s,
against 70.2 s on the vendor library, with equal rows and order. A control that
re-ran `ANALYZE` at 24 samples keeps the bad plan, so the gain comes from the
extra samples, not from re-running `ANALYZE`.

Cost: full-database `ANALYZE` time is flat from 24 to 256 samples (Emby 20.9-24.3
s, Plex 5.3-5.4 s). The cost is per connection open and linear in the count. On a
Plex library one open costs 1.734 ms and 359826 bytes of schema memory at 24
samples, against 3.374 ms and 741317 bytes at 64. Of 232 Plex query plans, 229
are identical at 24 and 64; three tag-count shapes change plan, from 0.2-0.6 ms
to 0.8 ms.

Scope: Plex runs bare `ANALYZE` through our library, so the library's count
decides what Plex writes. Emby's writer is the maintenance CLI, plus the library
itself when runtime optimize is enabled (literal
`SQLITE3_DISABLE_RUNTIME_OPTIMIZE=0`; its FULL tier runs `ANALYZE main;`), so a
CLI-only raise would fix the search for Emby; the count applies to every target
because the user chose one count for all of them.

Reversal: lowering the count is one flag edit plus one gate line, but a database
analyzed at 64 keeps its samples until the next `ANALYZE`, and re-analyzing at
24 samples brings back the bad plan (the 24-sample control kept it).

Rejected: stat4 row filter (skip `sqlite_stat4` rows for `ItemLinks2` and
`ItemPeople2` at load, with 48 samples on `AncestorIds2`) -- it fixes the search
(0.099 s against 69.4 s on the vendor library) but skips statistics for named
tables and queries, needs an amalgamation patch to carry on every SQLite pin,
depends on Emby table names, and moves the compile list shared with Plex; the
owner requires that no table or query skips stat4.
Rejected: 48 samples -- it fixes the search but the margin is thin: at 48 the
library's ancestor ranks 24th and the largest unsampled ancestor holds 5287 rows,
while 128 samples leave none above 1269 rows.
