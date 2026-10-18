# Platforms where DBIx::QuickDB does not work yet

Task brief for an agent asked to make QuickDB work on these platforms. Found
2026-10-18 while giving every guest of the owner's Perl test lab PostgreSQL and
MariaDB binaries for QuickDB (version 0.000065). Nothing here has been fixed.

Windows is a low-priority platform for this distribution (`RULINGS.md`,
2026-08-15). This brief exists because the owner asked for it; it does not
make Windows work a priority. Ask the owner which gaps to take on, and in what
order, before starting.

Each gap below is independent. Where a gap is a decision rather than a bug
(for example, whether QuickDB should support Strawberry at all), stop and ask.

---

## 1. Strawberry Perl (MSWin32): no server can start

**Symptom.** Every `build_db` for PostgreSQL or MariaDB dies with
`POSIX::setsid not implemented on this architecture` at
`lib/DBIx/QuickDB/Watcher.pm` (the `POSIX::setsid()` call in `start`). The
pseudo-forked child then keeps running the caller's code, so the caller's
output appears twice, and a second attempt dies with `Did not get watcher
pid!`. SQLite is unaffected (no watcher). Seen on Strawberry 5.24 through 5.42.

**Why.** `Watcher::start` is Unix process management: fork, `setsid`,
`setpgrp`, double-fork, `POSIX::_exit`. On MSWin32 `fork` is an interpreter
thread, so none of that works, and the watcher's whole job (own the server's
lifetime, clean up when the parent dies) needs a different mechanism there.
The test suite already avoids fork on MSWin32 for its own per-install
children (it launches a fresh perl; see `AGENTS.md`, "Fan-out and knobs"),
which is the likely model for a Windows watcher.

**Expect more behind it.** Fixing the watcher alone is not enough:

- MySQL-family configs set `skip_networking` and use a Unix socket. Native
  Windows MariaDB has no Unix sockets; it needs TCP on 127.0.0.1 (a free port)
  or a named pipe, and the DSN must follow.
- The PostgreSQL driver connects through a socket directory
  (`unix_socket_directories` and `host=<dir>` in `Driver/PostgreSQL.pm`).
  PostgreSQL 13+ supports Unix-domain sockets on Windows 10+, so this may
  work as is; verify before switching it to TCP.
- Stopping a server: signals do not exist; `pg_ctl stop` and
  `mariadb-admin shutdown` (or `taskkill`) are the tools.
- `pg_ctl start` called directly from PowerShell never returned in the lab
  (postgres inherits the output pipe); start it detached.

**Decision for the owner first:** support Strawberry (new watcher mechanism,
TCP everywhere) or document it as unsupported and skip cleanly.

## 2. Cygwin: MariaDB dies at startup

**Symptom.** With Cygwin's MariaDB (10.11.19 tested), the server dies with
`InnoDB: Cannot map innodb_buffer_pool_size_max=8388608m`. Started by hand,
it runs once `innodb_buffer_pool_size_max=256M` is set.

**Why.** MariaDB 10.11+ reserves address space for the buffer pool's maximum
size, and that mapping fails on Cygwin. QuickDB's generated config sets
`innodb_buffer_pool_size` (20M, in `Driver/MySQL.pm`) but not
`innodb_buffer_pool_size_max`, and there is no hook for a caller to add a
server option.

**Likely fix.** Set `innodb_buffer_pool_size_max` in the MariaDB config on
Cygwin (or always, sized to match `innodb_buffer_pool_size`), only for
servers that know the option: older servers refuse unknown options.

## 3. Cygwin: PostgreSQL needs cygserver

**Symptom.** `initdb` fails with `shmget: Function not implemented` unless
Cygwin's `cygserver` is running. With it running, QuickDB's PostgreSQL driver
works on Cygwin as is.

**Likely fix.** Not QuickDB's to start. A clear error (or `viable` reporting
"cygserver is not running") would save users the debugging. Check with
`cygrunsrv -Q cygserver` or by trying `shmget` once.

## 4. Cygwin: a native install on PATH can be mixed with Cygwin's

**Symptom (observed once, not yet traced through the code).** With native
Windows MariaDB (`C:\mariadb\bin`) and Cygwin's MariaDB both on PATH, QuickDB
used Cygwin's `mariadbd` with the native `mariadb-install-db.exe`, which failed
with `unknown variable defaults-file`. Putting `/usr/sbin` first on PATH
avoided it.

**Where to look.** `Driver/MariaDB.pm` `provider_info` is meant to stop
exactly this pairing (helper from the server's own install root). Find why it
did not here: `.exe` names, `/cygdrive/c/...` paths, or Cygwin's server in
`/usr/sbin` with its helper in `/usr/bin`.

## 5. Distro MySQL builds are not recognized

**Symptom.** Ubuntu 26.04's MySQL 8.4.11 (`mysql-server-core`) is rejected by
every MySQL-family driver: "Installed MySQL is not MySQL Community Server",
"not MariaDB", "not Percona Server".

**Why.** `Driver/MySQLCom.pm` identifies Oracle MySQL by matching its provider
name in `mysqld -V`. Ubuntu's build prints `Ver 8.4.11-0ubuntu0.26.04.1 for
Linux on x86_64 ((Ubuntu))`, with no "MySQL Community Server". Debian and
other distro builds likely look the same.

**Decision for the owner:** recognize distro builds of Oracle MySQL (for
example: a `-V` line that is not MariaDB or Percona), or keep requiring the
Oracle build.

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
binaries installed, nothing running and no data dir, and DBIx::QuickDB plus
the drivers in every perl. `sys-lab` copies the current directory into a
throwaway VM per run, so run it from this checkout:

```
~/systems/bin/sys-lab run windows --perl 5.42 -- "prove -lr t/Drivers"      # Strawberry
~/systems/bin/sys-lab run windows --perl cygwin -- 'prove -lr t/Drivers'     # Cygwin
~/systems/bin/sys-lab run ubuntu --keep -- true; ~/systems/bin/sys-lab ssh ubuntu   # poke by hand
```

- Windows: Strawberry perls 5.24-5.42; native PostgreSQL 18.6 in
  `C:\pgsql\bin` and MariaDB 11.8.9 in `C:\mariadb\bin`, both on the machine
  PATH. Cygwin perl 5.44 with Cygwin's PostgreSQL 18.6 and MariaDB 10.11.19;
  each Cygwin login shell starts cygserver and puts `/usr/sbin` first.
- To reproduce gap 5 on Ubuntu, install `mysql-server-core` on a `--keep`
  copy (the image carries MariaDB from mariadb.org).
- Keep your own timer on every run and investigate a hang before stopping it
  (`~/systems/lab/README.md`, "Timeouts are the agent's job"). Test the
  installed CPAN copy and this checkout separately: the images carry 0.000065
  in site_perl, so use `-Ilib` (as `prove -l` does) for the checkout.
