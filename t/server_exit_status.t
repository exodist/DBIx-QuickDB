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

use FindBin qw/$Bin/;
use lib "$Bin/lib";

use DBIx::QuickDB::Watcher;
use QDB::FakeDriver;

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
    # server is dead -- an inherited SIGCHLD disposition of IGNORE makes the
    # kernel auto-reap the server behind the watcher's back, and this is the
    # result the watcher then sees. Reporting it collected would make teardown
    # skip the kill and orphan a LIVE server holding the data dir, so only a
    # real reap counts.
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

# ---------------------------------------------------------------------------
# Integration. Everything above tests _reap_server in isolation, which proves
# the helper works but NOT that anything calls it. Removing the _reap_server
# call from the watch loop entirely used to leave the whole suite passing, so
# these drive a REAL watcher and a REAL Driver::start against a server whose
# behavior the test dictates (QDB::FakeDriver, no database binaries needed).
# ---------------------------------------------------------------------------

subtest watch_loop_records_status_and_start_fails_fast => sub {
    my $dir = tempdir(CLEANUP => 1);

    local $ENV{QDB_START_TIMEOUT} = 30;

    my $db = QDB::FakeDriver->new(
        dir       => $dir,
        exit_code => 7,
        cleanup   => 0,
        autostart => 0,
    );

    my $start = time;
    my $ok    = eval { $db->start; 1 };
    my $err   = $@;
    my $took  = time - $start;

    ok(!$ok, "start() failed for a server that exited during startup");

    # The timeout is 30s and the server dies in milliseconds. Anything near the
    # timeout means the loop is not reaping and start() is falling back to
    # waiting the whole thing out -- which is exactly the bug.
    ok($took < 10, "Failed fast (${\ sprintf('%.2f', $took)}s) rather than waiting out the 30s timeout");

    like($err, qr/exited during startup/, "Reported a startup exit, not a timeout");
    like($err, qr/exit value 7/, "Carried the server's decoded exit value end to end");
};

subtest watch_loop_records_a_signalled_server => sub {
    my $dir = tempdir(CLEANUP => 1);

    local $ENV{QDB_START_TIMEOUT} = 30;

    # Aborts itself; the wait status carries a signal rather than an exit code.
    my $db = QDB::FakeDriver->new(
        dir          => $dir,
        start_script => 'kill("ABRT", $$); sleep 30',
        cleanup      => 0,
        autostart    => 0,
    );

    my $ok  = eval { $db->start; 1 };
    my $err = $@;

    ok(!$ok, "start() failed for a server killed by a signal");
    like($err, qr/killed by signal 6/, "Decoded the terminating signal rather than an exit value");
};

subtest watcher_owns_child_reaping_regardless_of_the_caller => sub {
    # watch() takes SIGCHLD back to DEFAULT before spawning, so the server is
    # forked by a process that will reap it rather than one whose inherited
    # disposition lets the kernel collect it first. Deleting that one line left
    # the entire suite green, so this pins it.
    #
    # The check reads the disposition the SERVER was handed, which is the
    # watcher's at fork time. That needs a /bin/sh server: perl resets SIGCHLD
    # at interpreter startup and so could never report what it inherited.
    # Linux specifically, not merely "a readable /proc/self/status": other
    # procfs implementations (FreeBSD, NetBSD, Solaris) expose that path in a
    # different format with no SigIgn: line, where the grep below would write an
    # empty file and the parse would fail instead of skipping.
    skip_all "Needs Linux /proc/self/status to read the inherited signal mask"
        unless $^O eq 'linux' && -r '/proc/self/status';

    my $dir  = tempdir(CLEANUP => 1);
    my $out  = "$dir/siginfo";

    local $ENV{QDB_START_TIMEOUT} = 5;
    local $SIG{CHLD} = 'IGNORE';    # the hostile disposition to inherit

    my $db = QDB::FakeDriver->new(
        dir          => $dir,
        shell_script => "grep ^SigIgn: /proc/self/status > '$out'; exit 0",
        cleanup      => 0,
        autostart    => 0,
    );

    eval { $db->start; 1 };    # fails: no socket is ever created

    ok(-f $out, "The server recorded the signal mask it was handed") or return;

    open(my $fh, '<', $out) or die "Could not read '$out': $!";
    chomp(my $line = <$fh> // '');
    close($fh);

    my ($hex) = $line =~ m/SigIgn:\s*([0-9a-fA-F]+)/;
    ok(defined $hex, "Parsed SigIgn from '$line'") or return;

    # SIGCHLD is 17 on Linux, so bit 16 of the ignored-signal mask.
    my $chld_bit = hex($hex) & (1 << 16);

    is($chld_bit, 0, "The server was spawned with SIGCHLD NOT ignored, so the watcher can reap it")
        or diag("SigIgn=$hex -- the watcher passed on the caller's ignored SIGCHLD, so the kernel will reap the server and no exit status can ever be recorded");
};

subtest vanished_server_does_not_block_data_dir_cleanup => sub {
    my $dir = tempdir(CLEANUP => 1);

    # A pid that is gone: kill() fails with ESRCH. _watcher_kill used to die
    # there ("Could not send kill signal"), and that die propagates out of
    # _do_watch, which exits WITHOUT reaching the remove_tree below it -- so the
    # disposable data dir leaked. Reachable whenever something outside the
    # watcher collected the server.
    my $pid = fork();
    die "Could not fork: $!" unless defined $pid;
    if (!$pid) { POSIX::_exit(0) }
    waitpid($pid, 0);

    my $ok = eval { DBIx::QuickDB::Watcher->_watcher_kill('TERM', $pid, 'KILL'); 1 };

    ok($ok, "_watcher_kill returns instead of dying when the server is already gone")
        or diag("died: $@");

    # And the whole teardown completes, including the removal it guards.
    my $ddir = tempdir(CLEANUP => 1);
    open(my $fh, '>', "$ddir/payload") or die "Could not write payload: $!";
    close($fh);

    my $done = eval {
        DBIx::QuickDB::Watcher->_watcher_terminate(
            send_sig    => 'TERM',
            got_sig     => 'TERM',
            pid         => $pid,
            dir         => $ddir,
            delete_data => 1,
        );
        1;
    };

    ok($done, "_watcher_terminate completed for an already-collected server") or diag("died: $@");
    ok(!-d $ddir, "The disposable data dir was removed rather than leaked");
};

done_testing;
