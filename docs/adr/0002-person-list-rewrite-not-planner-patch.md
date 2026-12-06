# Rewrite the Emby Person List; Do Not Patch the Planner

Status: accepted
Date: 2026-12-06

The Emby 4.10.3 person list (person-items) gets a rewrite, the
`fanout+person_list` family: its two membership terms
`(A.Id in WithAncestors OR A.Id in WithItemLinkItemIds)` become correlated
`EXISTS` probes over the two CTEs, the form the fan-out family already uses. The
family is opt-out and default-on (`SQLITE3_DISABLE_EMBY_PERSON_LIST_REWRITE`).

Why: with the library's `sqlite_stat4` statistics the planner prices each
`IN (SELECT ...)` at SQLite's fixed 25 rows, while one of the two subqueries
holds 1,750,954 rows. A planner trace and a one-change differential (the 25-row
guess against the real subquery size) confirm the cause. On the emby-trial copy
the unrewritten statement takes 2.7-3.3 s with the library at 24 or 48 samples
and with the stored statistics, and 3.0-4.6 s on the previous release's library.
The vendor library takes 0.51-0.56 s, and the library with statistics removed
0.41-0.50 s. The rewrite takes 0.019-0.057 s on every engine and statistics
state, with rows and order equal to the vendor's (5 persons, 2-5111 items).

Cause of the regression: Emby 4.9.3 person lists take 0.375-0.389 s (large
persons) and 0.076-0.082 s (small ones) on the previous release. Emby 4.10.3
added the `OR` arm that sends the page down this plan, so the slowdown comes
from the app, and no earlier release of this library had a rewrite for it.

Cost: a new Emby family (matcher, emitter, mode row, knob, fixtures, smoke
rows, docs) and a shadow census like the other 4.10.3 families. It matches only
this one shape and fails open to the vendor SQL.

Reversal: setting the knob to literal `1` turns the family off with a container
recreation; the page then runs the vendor SQL at the speeds above.

Rejected: a planner patch for the fixed 25-row `IN` guess (an amalgamation
patch carried on every SQLite pin). It brings the page to 0.52 s, but it moves
53 plans on the emby-trial copy and 50 on the emby-1 copy, 10 of them past the
vendor library, so it breaks the rule that no shape is slower than the previous
release. A rewrite of one shape changes no other plan.
