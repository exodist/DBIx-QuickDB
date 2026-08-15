# RULINGS.md

Decisions the owner has already made. A recorded ruling stands until the owner
changes it.

Read this file when a decision is in front of you, not for general context.
When new evidence — a bug report, a pull request, a user request, a changed
constraint — suggests a ruling needs revisiting, flag it for the owner rather
than acting against it. See `~/projects/Agents/AGENTS.md` under "Rulings".

Newest first. Each entry gives the date, what was ruled, and enough evidence
for the next reader to judge whether the situation has changed.

---

## 2026-08-15 — The Windows-only `t/Pool/sqlite.t` exit 255 is not pursued

**Ruling: leave the failure on the CPAN Testers matrix.** Do not spend
significant effort on it without a bug report or pull request from someone who
actually hit it.

Symptom: on MSWin32 the isolated SQLite install child exits 255 with no output
on either stream, so the file reports `Tests: 0` and `No plan found in TAP
output`. All of that child's TAP lives inside a streamed subtest, so a top-level
count of zero is expected fallout, not a second bug.

What the 0.000065 instrumentation established:

- The child died inside `DBIx::QuickDB::Pool->new(cache_dir => ':::SOMETHING
  FAKE')` at `t/Pool/Pool.pm:441`. The only OS-level operation there is `-d` on
  a path whose leading colons are Windows drive/ADS syntax.
- No exception escaped the test body — the recorded phase never advanced to
  `install body did not return normally`, which is the path an escaping
  exception takes.
- The exit was silent, which rules out an uncaught `die`, a bail-out, and a
  Test2 IPC abort. Every one of those prints first.
- Representative report GUID `68cbf7eb-6ca4-1014-a363-f29eb03d33c9`
  (0.000065, Strawberry perl 5.12.3, Win7 x86).

Intermittent, and confined to that one smoker: the same statement is present in
0.000060 through 0.000065, and `t/Pool/sqlite.t` died in 0.000060 and 0.000065
but passed in 0.000062 and 0.000063. The MSWin32 perl 5.42.2 smoker passes it.
No other platform is affected.

Reason: Windows is a low-priority platform for this distribution, and the
failure is rare even there. Finishing the diagnosis needs a Windows box, which
is not worth the cost on speculation.

Revisit if: someone reports hitting it in real use, a pull request arrives, or
the failure spreads beyond that one old Windows smoker.
