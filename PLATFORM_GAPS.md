# Platform gaps

Platforms where DBIx::QuickDB servers did not start, found 2026-10-18 while
giving every guest of the owner's Perl test lab PostgreSQL and MariaDB
binaries (QuickDB 0.000065). Each was walked with the owner the same day;
`RULINGS.md` records the two that were decisions. Status as of 0.000066:

| Gap | Status |
|---|---|
| 1. Strawberry Perl (MSWin32): no server can start | **Unsupported by ruling.** Server drivers report not viable; suites skip |
| 2. Cygwin MariaDB dies at startup | Fixed |
| 3. Cygwin PostgreSQL needs cygserver | Clear `viable()` reason; cygserver remains the user's job |
| 4. Cygwin picks native Windows binaries from PATH | Fixed |
| 5. Distro MySQL builds not recognized | Fixed (ruling: accept them) |

Windows remains a low-priority platform (`RULINGS.md`, 2026-08-15).

---

## 1. Strawberry Perl (MSWin32)

`Watcher::start` is Unix process control: fork, `setsid`, `setpgrp`,
double-fork, `POSIX::_exit`. On MSWin32 `setsid` died with `not implemented on
this architecture`, and the pseudo-forked child kept running the caller's code
(duplicate output, then `Did not get watcher pid!` on a retry).

Ruled unsupported (`RULINGS.md`, 2026-10-18). PostgreSQL and the MySQL-family
drivers return "Starting a ... server is not supported on MSWin32" from
`viable()` for bootstrap/autostart (`Driver::_watcher_unsupported_reason`), and
`Watcher->start` croaks before forking. SQLite and DuckDB (no watcher) are
unaffected.

If the ruling is ever revisited, support needs more than a Windows watcher:

- Native Windows MariaDB has no Unix socket: TCP on 127.0.0.1 with a free port,
  or a named pipe, and the DSN must follow. The config sets `skip_networking`.
- PostgreSQL 13+ supports Unix-domain sockets on Windows 10+, so the socket
  directory DSN may work as is; verify first.
- No signals: stop with `pg_ctl stop`, `mariadb-admin shutdown` or `taskkill`.
- `pg_ctl start` from PowerShell never returned in the lab (postgres inherits
  the output pipe); start it detached.

## 2. Cygwin MariaDB: `Cannot map innodb_buffer_pool_size_max`

MariaDB 10.11+ reserves address space for the buffer pool maximum, 8T by
default, which Cygwin cannot map. The base MySQL config now sets
`loose-innodb_buffer_pool_size_max = 20M` beside the 20M pool. Measured on
Cygwin 10.11.19: it starts, and a caller-set larger
`innodb_buffer_pool_size` raises the max with it. MySQL ignores the `loose-`
option. Callers could always add server options with
`config => {mysqld => {...}}`; the brief's "no hook" was wrong.

## 3. Cygwin PostgreSQL needs cygserver

Without cygserver, `shmget` fails with ENOSYS and `initdb` dies with "could
not create shared memory segment: Function not implemented". On Cygwin,
PostgreSQL's `viable()` now probes `shmget` (`_cygwin_has_shm`) and names
cygserver. Starting it is the user's job. `cygrunsrv -Q` was not used as the
check: cygserver can run outside the service manager, and the probe tests
what PostgreSQL actually needs.

## 4. Cygwin picked native Windows binaries

Cygwin inherits the Windows PATH. With `C:\mariadb\bin` first, QuickDB took
the native server, client and `mariadb-install-db.exe`, which rejects
`--defaults-file` (the reported `unknown variable defaults-file`). With
`/usr/sbin` first but the native directory before `/usr/bin`, the installer
was correctly refused but the client was still native. PostgreSQL had the same
exposure. Every database binary lookup now goes through
`DBIx::QuickDB::Util::find_bin`, which skips `/cygdrive` on Cygwin.

## 5. Distro MySQL builds

`MySQLCom::verify_provider` required "MySQL Community Server" in `mysqld -V`.
Ubuntu prints `Ver 8.4.11-0ubuntu0.26.04.1 for Linux on x86_64 ((Ubuntu))`.
It now accepts any versioned `-V` that is neither MariaDB nor Percona.
Verified against Ubuntu 26.04's `mysql-server-core` in the lab.

## Not QuickDB bugs (do not chase)

- **OpenBSD and NetBSD PostgreSQL start failures** are System V semaphore
  limits on the smoker (`AGENTS.md`, "BSD smoker failures").
- **MariaDB 10.11.16, 11.4.10, 11.8.6, 12.2.2, 12.3.1** are refused on
  purpose (MDEV-38811 hang). Ubuntu 26.04 and MidnightBSD ship affected
  versions; the lab took MariaDB from elsewhere instead.
- **DBD::MariaDB 1.24 does not link on Strawberry 5.40 and newer** (UCRT C
  runtime: `undefined reference to __imp___pioinfo` from `dbdimp.h`). The lab
  builds it with that block compiled out; that is DBD::MariaDB's problem.

---

## Reproducing in the lab

The owner's lab (`~/systems/lab/README.md`) has every platform above with the
binaries installed. `sys-lab` copies the current directory into a throwaway VM
per run, so run it from this checkout:

```
~/systems/bin/sys-lab run windows --perl 5.42 -- "prove -lr t/Drivers"      # Strawberry
~/systems/bin/sys-lab run windows --perl cygwin -- 'prove -lr t/Drivers'     # Cygwin
~/systems/bin/sys-lab run ubuntu --keep -- true; ~/systems/bin/sys-lab ssh ubuntu   # poke by hand
```

- Windows: Strawberry perls 5.24-5.42; native PostgreSQL 18.6 in
  `C:\pgsql\bin` and MariaDB 11.8.9 in `C:\mariadb\bin`, both on the machine
  PATH. Cygwin perl 5.44 with Cygwin's PostgreSQL 18.6 and MariaDB 10.11.19.
  Each Cygwin login shell starts cygserver and puts `/usr/sbin` first; the lab
  README covers checking, stopping and restarting cygserver.
- Ubuntu's MySQL: `sudo apt-get install -y mysql-server-core mysql-client-core`
  on a `--keep` copy (it replaces the image's MariaDB from mariadb.org).
- Keep your own timer on every run and investigate a hang before stopping it
  (`~/systems/lab/README.md`, "Timeouts are the agent's job"). The images
  carry 0.000065 in site_perl, so use `-Ilib` (as `prove -l` does) to test this
  checkout.
