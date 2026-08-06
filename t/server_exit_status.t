use strict;
use warnings;

use Test2::V0;
use POSIX qw/:sys_wait_h/;
use File::Temp qw/tempdir/;

# Without this, "sleep 0.05" below is CORE::sleep(0) and each 100-iteration poll
# budget collapses from 5 seconds to about 5 milliseconds -- which is enough
# unloaded but flakes under the suite's own -j16 load.
use Time::HiRes qw/sleep/;

# Everything here is POSIX process semantics: zombies, ECHILD, SIGCHLD auto-reap,
# and a terminating signal encoded in the low 7 bits of the wait status. On
# MSWin32 perl sets $? as (exitcode & 0xff) << 8, so those bits are always zero
# and "$status & 127 == 9" can never hold. The watcher itself is never built
# there either -- SQLite and DuckDB are the usable drivers on Windows and both
# make start/stop no-ops -- so there is nothing for this file to cover. Matches
# the guards in t/watcher_owner_death.t, t/watcher_fast_kill.t, t/fast_destroy.t,
# t/clone_cleanup.t and t/stop_socket_cleanup.t.
skip_all "POSIX wait-status and zombie semantics do not exist on $^O"
    if $^O eq 'MSWin32';

use DBIx::QuickDB::Watcher;

# The watcher's server is its own child and nothing else reaps it, so a server
# that dies on its own used to linger as a zombie for the life of the watcher.
# kill(0) succeeds on a zombie, so the owning process could not tell a crashed
# server from a slow one: start() reported "server process is alive (pid N)" for
# a server that had already aborted, and waited out the entire start timeout
# instead of failing in the ~100ms the server took to die.
#
# The watcher now reaps the server and records its wait status in the instance
# dir, which is the only channel available -- the owner is not the server's
# parent, so it cannot waitpid.

my $dir = tempdir(CLEANUP => 1);

# Read the recorded wait status. Returns -1 rather than dying when the file is
# absent, so a poll budget exhausted on a loaded host fails the assertion that
# follows instead of aborting the whole file with "Dubious".
sub read_status {
    my ($file) = @_;

    open(my $fh, '<', $file) or do {
        diag("Could not open '$file': $!");
        return -1;
    };
    chomp(my $status = <$fh> // '');
    close($fh);

    return length($status) ? $status : -1;
}

subtest zombie_defeats_kill_0 => sub {
    my $pid = fork();
    die "Could not fork: $!" unless defined $pid;
    if (!$pid) { POSIX::_exit(0) }

    # Give it a moment to exit without reaping it.
    sleep 1;

    ok(kill(0, $pid), "kill(0) still succeeds on the unreaped (zombie) child")
        or diag("This premise is what made the old 'alive' probe wrong");

    waitpid($pid, 0);
};

subtest reap_records_status => sub {
    my $sdir = tempdir(CLEANUP => 1);
    my $file = DBIx::QuickDB::Watcher->server_exit_status_file($sdir);

    my $pid = fork();
    die "Could not fork: $!" unless defined $pid;
    if (!$pid) { POSIX::_exit(42) }

    ok(!-f $file, "No status file before the reap");

    # Poll exactly as the watch loop does.
    my $reaped = 0;
    for (1 .. 100) {
        $reaped = DBIx::QuickDB::Watcher->_reap_server($pid, $sdir);
        last if $reaped;
        sleep 0.05;
    }

    ok($reaped, "Reaped the exited child");
    ok(-f $file, "Status file was written");

    my $status = read_status($file);

    is($status >> 8, 42, "Recorded the child's exit value");
    is($status & 127, 0, "No terminating signal recorded");

    # A second call cannot reap again (waitpid now returns -1), so it reports
    # not-collected -- only a real reap counts, per the SIGCHLD-ignore hazard
    # covered below. This is harmless because the watch loop latches the first
    # true result and stops calling. It must stay quiet and leave the recorded
    # status alone.
    ok(!DBIx::QuickDB::Watcher->_reap_server($pid, $sdir), "Re-reap reports not-collected and does not die");
    ok(-f $file, "Re-reap left the recorded status in place");
};

subtest reap_records_signal => sub {
    my $sdir = tempdir(CLEANUP => 1);
    my $file = DBIx::QuickDB::Watcher->server_exit_status_file($sdir);

    my $pid = fork();
    die "Could not fork: $!" unless defined $pid;
    if (!$pid) { sleep 30; POSIX::_exit(0) }

    kill('KILL', $pid);

    my $reaped = 0;
    for (1 .. 100) {
        $reaped = DBIx::QuickDB::Watcher->_reap_server($pid, $sdir);
        last if $reaped;
        sleep 0.05;
    }

    ok($reaped, "Reaped the killed child");

    is(read_status($file) & 127, 9, "Recorded SIGKILL as the terminating signal");
};

subtest running_server_is_not_reaped => sub {
    my $sdir = tempdir(CLEANUP => 1);
    my $file = DBIx::QuickDB::Watcher->server_exit_status_file($sdir);

    my $pid = fork();
    die "Could not fork: $!" unless defined $pid;
    if (!$pid) { sleep 30; POSIX::_exit(0) }

    ok(!DBIx::QuickDB::Watcher->_reap_server($pid, $sdir), "Live child is not reported reaped");
    ok(!-f $file, "No status file written for a live server");

    kill('KILL', $pid);
    waitpid($pid, 0);
};

subtest missing_child_is_not_reported_collected => sub {
    my $sdir = tempdir(CLEANUP => 1);
    my $file = DBIx::QuickDB::Watcher->server_exit_status_file($sdir);

    # A pid that is not our child: waitpid returns -1. That does NOT prove the
    # server is dead -- a SIGCHLD disposition of IGNORE in the owning
    # application is inherited across fork and preserved across exec, and makes
    # the kernel auto-reap the server behind the watcher's back. Reporting it
    # collected would make teardown skip the kill and orphan a LIVE server
    # holding the data dir, so only a real reap counts.
    ok(!DBIx::QuickDB::Watcher->_reap_server($$, $sdir), "Non-child pid is NOT reported collected");
    ok(!-f $file, "No status invented for a pid whose status we cannot read");
};

subtest sigchld_ignore_auto_reap => sub {
    my $sdir = tempdir(CLEANUP => 1);
    my $file = DBIx::QuickDB::Watcher->server_exit_status_file($sdir);

    # The inherited-SIG_IGN case: with SIGCHLD ignored the kernel reaps the
    # child itself. Note it does NOT make waitpid return -1 for a LIVE child --
    # that still returns 0. -1 appears only once the child has died and been
    # auto-reaped, at which point its status is gone for good.
    #
    # So this is the one route by which a server can vanish without
    # _reap_server ever seeing a real reap. It must report not-collected, so
    # teardown still takes its normal kill path rather than assuming the job is
    # done, and it must not invent a status it never read.
    my $pid;
    {
        local $SIG{CHLD} = 'IGNORE';

        $pid = fork();
        die "Could not fork: $!" unless defined $pid;
        if (!$pid) { POSIX::_exit(7) }

        is(DBIx::QuickDB::Watcher->_reap_server($pid, $sdir), 0, "A live child reports not-collected (waitpid gave 0)");

        # Wait for the kernel to auto-reap, which is what makes waitpid return -1.
        my $gone = 0;
        for (1 .. 100) {
            $gone = (waitpid($pid, WNOHANG) < 0) ? 1 : 0;
            last if $gone;
            sleep 0.05;
        }

        ok($gone, "Kernel auto-reaped the child, so waitpid now returns -1");

        is(
            DBIx::QuickDB::Watcher->_reap_server($pid, $sdir),
            0,
            "An auto-reaped child still reports not-collected, so teardown keeps its kill path"
        );
    }

    ok(!-f $file, "No status invented for a child whose status the kernel consumed");
};

subtest reap_survives_unwritable_dir => sub {
    my $pid = fork();
    die "Could not fork: $!" unless defined $pid;
    if (!$pid) { POSIX::_exit(0) }

    my $reaped = 0;
    for (1 .. 100) {
        # Recording must never die -- that would take the watcher down and
        # orphan a live server.
        $reaped = DBIx::QuickDB::Watcher->_reap_server($pid, "$dir/does/not/exist");
        last if $reaped;
        sleep 0.05;
    }

    ok($reaped, "Reaped even though the status file could not be written");
};

done_testing;
