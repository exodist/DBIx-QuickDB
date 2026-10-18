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

## 2026-10-18 — Distro builds of Oracle MySQL count as MySQL Community Server

**Ruling: `MySQLCom` accepts any `mysqld -V` with a version that is neither
MariaDB nor Percona**, not only builds that print "MySQL Community Server".
No allow-list of distro markers.

Evidence: Ubuntu 26.04's MySQL 8.4.11 prints `Ver 8.4.11-0ubuntu0.26.04.1 for
Linux on x86_64 ((Ubuntu))` and was refused by every MySQL-family driver
(`PLATFORM_GAPS.md`, gap 5). Debian, Homebrew and ports builds carry their own
markers the same way, and Ubuntu is the common CI image.

Rules out: requiring Oracle's own build; a list of known distro markers that
needs upkeep.

Revisit if: a MySQL-compatible fork that is not Oracle MySQL gets picked up as
it and misbehaves.

---

## 2026-10-18 — Server drivers are unsupported on Strawberry Perl (MSWin32)

**Ruling: declare it unsupported and fail cleanly.** PostgreSQL and the
MySQL-family drivers report themselves not viable for bootstrap/autostart on
MSWin32, and `Watcher->start` refuses before forking. No Windows watcher, no
TCP/named-pipe transport. SQLite and DuckDB (no watcher) stay supported.

Symptom it replaces: `POSIX::setsid not implemented on this architecture` in
`Watcher::start`, after which the pseudo-forked child kept running the
caller's code (duplicate output) and a retry died with `Did not get watcher
pid!`. Seen in the owner's lab on Strawberry 5.24-5.42 (`PLATFORM_GAPS.md`,
gap 1).

Reason: no known user; full support means a second watcher mechanism, TCP
with port picking for the MySQL family, signal-free shutdown, and a permanent
Windows twin for every watcher change. Windows is already low priority
(2026-08-15 ruling below). Adding support later breaks nobody.

Revisit if: a real Strawberry user asks for it, or a pull request arrives.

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
