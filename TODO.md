# TODO

Known gaps found while fixing other things, recorded rather than fixed
(owner, 2026-10-18). Each is small and has no report of anyone hitting it.

- **`DBIx::QuickDB::Util` has no POD.** Every export (`clone_dir`,
  `strip_hash_defaults`, `env_timeout`, `find_bin`, the removal helpers,
  `disconnect_dbi_handles`) is undocumented, although every shipped module is
  meant to have POD.
- **Percona XtraDB Cluster is not recognized.** `Driver::Percona` matches
  `Percona Server` in `mysqld -V`; XtraDB Cluster builds print `Percona XtraDB
  Cluster` and are, correctly, excluded from `MySQLCom` too, so no driver
  takes them. No known user.
- **`Driver::start` trusts a stale socket file.** It returns at once when
  `-S $socket` is true, without checking that a server is behind it, and the
  readiness wait only runs after a launch. Only reachable if a socket outlives
  its server in an instance dir.
- **`t/lib/QDB/Installs.pm` uses plain `can_run` for the system install.** On
  Cygwin, `_system_matches` could classify a native Windows install found
  first on PATH as the system one, while the drivers (`find_bin`) skip it. The
  lab puts Cygwin's directories first, which hides it.
