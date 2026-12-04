# AGENTS.md

## MANDATORY: read the universal agent rules first

This project opts into shared agent guidance while keeping its own documents
authoritative for project-specific rules and design.

- Repository: `git@github.com:exodist/Agents.git`
- Expected location: `~/projects/Agents`

If `~/projects/Agents` does not exist, clone it before doing anything else:

    git clone git@github.com:exodist/Agents.git ~/projects/Agents

Then read `~/projects/Agents/AGENTS.md` and follow the shared guidance this
project has adopted. It points at task-specific guides and procedures.

All documents in THIS repository take priority over the shared repository.
Read the project documents named below; `AGENTS_OVERRIDE.md` records
declarations and explicit shared-rule overrides when present.

---

## What this project is

`DBIx::QuickDB` spins up throwaway database servers on demand — for tests, for
development, for anything that wants a real server without an installation
step. It ships drivers for PostgreSQL, MySQL, MariaDB, Percona, SQLite, and
DuckDB, a `Test2::Tools::QuickDB` front end for test suites, and a watcher
process that owns each server's lifetime and cleans up after it.

CPAN distribution name: `DBIx-QuickDB`. The checkout directory matches it.

This project opts into `~/projects/Agents/DATABASES.md` for shared database
test operations.

---

## Canonical sources of truth

1. **`AGENTS_OVERRIDE.md`** — this project's declarations and overrides.
2. **This file** — project context and conventions.
3. **POD under `lib/`** — the specification of shipped behavior.

There is no `ARCHITECTURE.md`. Where the shared documents assume one, the POD
and this file stand in for it.

---

## Testing

The suite runs ~5 minutes at `-j16`, so it uses a 600-second ceiling rather
than the shared 300-second default for concurrent runs:

```
~/projects/Agents/bin/agent-test-lock --timeout 600 -- prove --timer -Ilib -j16 -r t/
```

Before handing back anything that touches how modules are loaded — `@INC`,
`%INC`, `require`, re-exec, or a test that asserts on a module's path — also
run the release path once:

```
perl Makefile.PL && make && \
  ~/projects/Agents/bin/agent-test-lock --timeout 900 --jobs 16 -- make test
```

### The `~/dbs` per-install scan

`AUTHOR_TESTING=1`, which `agent-test-lock` sets, is what turns this on.
Without it the suite only exercises the system-installed database servers.

With it, the test helpers also scan `~/dbs/*/bin` for developer installs of
MariaDB, MySQL, Percona, and PostgreSQL, and run every applicable test once
per install — each in an isolated subprocess with that install's bin directory
prepended to `$PATH`. The scan is live: drop a new install under
`~/dbs/<name>/bin` and the next run picks it up; delete one and it disappears.
Nothing is hardcoded.

Unix uses real forks. MSWin32 launches a fresh Perl process instead, because
Test2 does not support Windows' thread-based pseudo-fork.

Nothing in `lib/` knows about `~/dbs` — it is a developer-only convention that
must never leak into shipped code.

### Fan-out and knobs

On Unix each test file runs up to `QDB_INSTALL_JOBS` (default 4) install
children at once, and `prove -j16` runs 16 files at once, so the worst-case
fan-out is ~64 install children, each with its own database server and watcher.
With a few installs, the default fan-out ran fine on the primary dev box (~2.5
minute suite). With many installs, or on a smaller machine, lower one or both
knobs (`QDB_INSTALL_JOBS=2` and/or `-j8`). System V IPC (PostgreSQL semaphores)
and RAM are what bite first.

Measured 2026-12-02 with 27 installs under `~/dbs` (13 MySQL-family, 14
PostgreSQL) plus the system MariaDB and PostgreSQL: the default fan-out
(`-j16`, `QDB_INSTALL_JOBS=4`) went over a 32G memory cap and was killed.
`QDB_INSTALL_JOBS=2` with `-j8` passed with a 22.0G memory peak, in about 15
minutes. With that many installs, run:

```
~/projects/Agents/bin/agent-test-lock --timeout 1200 --memory-max 32G -- \
    env QDB_INSTALL_JOBS=2 prove --timer -Ilib -j8 -r t/
```

The MSWin32 external-process path runs a test file's installs one at a time
and ignores `QDB_INSTALL_JOBS`. `prove` still runs separate test files
concurrently.

A healthy suite peaks around 16G of tmpfs and returns `/tmp` to a few hundred
MB when it exits normally. Anything else means debris from an earlier crashed
run — see `DATABASES.md`.

Two test-only switches:

- **`QDB_INSTALL_NO_FORK=1`** exercises the MSWin32 external-process path on
  Unix. A slower verification run, not the routine suite command:

      ~/projects/Agents/bin/agent-test-lock --timeout 600 -- \
          env QDB_INSTALL_NO_FORK=1 prove --timer -Ilib -j16 -r t/

  A child that dies on that path can leave no TAP at all, so it records the
  phase it reached in a scratch file the parent prints on a non-zero exit.
  That happens only when a flavor resolves to exactly ONE install — always
  SQLite and DuckDB, otherwise when the system install and `~/dbs` yield a
  single match between them. With two or more, each child's output is captured
  instead and no trace is written.

- **`QDB_INSTALL_EXTERNAL_TRACE`** keeps that trace file under a name you
  choose; the parent then neither renames nor deletes it. Use it for one
  command and one test file at a time, never globally — each run empties the
  path first, so concurrent files blank it under each other's children and mix
  up whose breadcrumbs are whose.

### BSD smoker failures: check SysV semaphores first

A CPAN Testers failure from OpenBSD or NetBSD where PostgreSQL does not start
(`initdb` or the server dies with "could not create semaphores", often "No
space left on device") is almost always the OS's System V semaphore limits,
not a bug here. PostgreSQL, including every throwaway server QuickDB starts,
takes SysV semaphores, and those systems' defaults are tiny (NetBSD: semmni
10, semmns 60): one server can exhaust them, and parallel tests always will.
Do not debug the code for these reports.

The fix is on the smoker's side:

- OpenBSD: `sysctl kern.seminfo.semmni=256 kern.seminfo.semmns=2048`
- NetBSD: `sysctl -w kern.ipc.semmni=256 kern.ipc.semmns=2048 kern.ipc.semmnu=256`

(add the same lines to `/etc/sysctl.conf` to keep them). The owner's Perl
test lab (`~/systems/lab/README.md`, `sys-lab run openbsd|netbsd`) has these
raised, so it will not reproduce such a failure; to confirm one, lower them on
a `--keep` copy and rerun.

### Windows, Cygwin and distro builds

`PLATFORM_GAPS.md` records the platform gaps found in the owner's lab: what
was fixed, why Strawberry Perl stays unsupported for servers, and how to
reproduce each. Read it before working on any of them.

---

## Editing the per-install test machinery

The parent process of a per-install test file must NEVER load `DBIx::QuickDB`,
its drivers, or `Test2::Tools::QuickDB`. The drivers capture `$PATH` at load
time (BEGIN blocks in the PostgreSQL driver) and in private lexical caches
(`%PROVIDER_CACHE` in the MySQL driver) that a forked child inherits, which
silently defeats the per-install `$PATH`. All DBIx::QuickDB code loads inside
the isolated children only, after their `$PATH` is set. Read the comments in
`t/lib/QDB/Installs.pm` before touching the test wrappers.

---

## Architecture quick-reference

Foundational rules to internalise before writing code here:

- Objects use the **inlined** `DBIx::QuickDB::Util::HashBase`, not
  `Object::HashBase`, so the distribution carries no runtime dependency for
  it. That file and `t/HashBase.t` are generated by Object::HashBase's
  `hashbase_inc.pl` — regenerate them, never hand-edit.
- `parent` for inheritance. Drivers subclass `DBIx::QuickDB::Driver`; the
  MySQL-family drivers chain through `DBIx::QuickDB::Driver::MySQL` and
  `::MySQLCom`.
- Every running server is owned by a watcher process whose title starts with
  `db-quick-watcher`. That title is a contract with
  `~/projects/Agents/bin/sweep-test-debris`, which uses it to refuse deleting
  a live data directory; the two change together.
- `lib/` must never assume `~/dbs`, or any other developer convention, exists.
