package DBIx::QuickDB::Watcher;
use strict;
use warnings;

our $VERSION = '0.000062';

use Carp qw/croak/;
use Cwd qw/abs_path/;
use Errno qw/ESRCH/;
use POSIX qw/:sys_wait_h/;
use Time::HiRes qw/sleep time/;
use Scalar::Util qw/weaken/;
use File::Path qw/remove_tree/;

# The directory this module was actually loaded from, resolved NOW rather than
# when a watcher is spawned.
#
# %INC is populated before this runs, and its value can be RELATIVE: both
# `prove -Ilib` (this distribution's own test command) and `use lib 'lib'`
# produce relative @INC entries, so $INC{...} comes back as
# 'lib/DBIx/QuickDB/Watcher.pm'. Resolving that later, at spawn time, would
# resolve it against whatever the process's cwd had become -- and an
# application is free to chdir between loading this module and starting a
# database. The watcher would then be handed whichever Watcher.pm happened to
# live under the new cwd, which is precisely the silent version skew in the
# teardown component that forwarding @INC exists to prevent.
my $LOADED_FROM = do {
    my $file = $INC{'DBIx/QuickDB/Watcher.pm'};

    my $dir;
    if (defined($file) && length($file)) {
        my $root = $file;
        $root =~ s{[\\/]?\QDBIx/QuickDB/Watcher.pm\E$}{};
        $dir = abs_path(length($root) ? $root : '.');
    }

    (defined($dir) && length($dir) && -d $dir) ? $dir : undef;
};

use DBIx::QuickDB::Util::HashBase qw{
    <db <args
    <server_pid
    <watcher_pid
    <master_pid
    <log_file
    <data_dir

    <stopped
    <eliminated
    <detached

    <delete_data
};

sub init {
    my $self = shift;

    $self->{+MASTER_PID} ||= $$;

    # Captured up front: wait() needs it after teardown, when the DB reference
    # has been weakened and may already be gone.
    $self->{+DATA_DIR} //= $self->{+DB}->dir;

    $self->{+LOG_FILE} = $self->{+DB}->gen_log;

    $self->start();

    weaken($self->{+DB}) if $self->{+MASTER_PID} == $$;
}

sub start {
    my $self = shift;
    return if $self->{+SERVER_PID};

    my ($rh, $wh);
    pipe($rh, $wh) or die "Could not open pipe: $!";

    my $pid = fork;
    die "Could not fork: $!" unless defined $pid;

    if ($pid) {
        close($wh);
        waitpid($pid, 0);
        chomp($self->{+WATCHER_PID} = <$rh>);
        chomp($self->{+SERVER_PID}  = <$rh>);
        close($rh);
        die "Did not get watcher pid!" unless $self->{+WATCHER_PID};
        die "Did not get server pid!"  unless $self->{+SERVER_PID};
        return;
    }

    close($rh);
    POSIX::setsid();
    setpgrp(0, 0);
    $pid = fork;
    die "Could not fork: $!" unless defined $pid;
    POSIX::_exit(0) if $pid;

    $wh->autoflush(1);
    print $wh "$$\n";

    # In watcher now
    eval { $self->watch($wh); 1 } or POSIX::_exit(1);
    POSIX::_exit(0);
}

# -I args for the re-exec'd watcher.
#
# This used to be a hardcoded '-Ilib', added unconditionally regardless of how
# the parent had actually resolved the module. '-Ilib' is relative to the CWD,
# so any process whose CWD happened to contain lib/DBIx/QuickDB/Watcher.pm ran a
# DIFFERENT version of the watcher than the process that spawned it -- observed
# with a checkout carrying an older copy in ./lib while a newer release was
# installed and loaded from site_perl. Silent version skew in the component that
# owns teardown.
#
# The parent's own resolution is the only correct answer, so forward it: the
# directory Watcher.pm was really loaded from first, followed by the rest of the
# parent's @INC (so the modules the watcher needs stay reachable under
# local::lib, perlbrew, etc).
#
# "First" is as close to a version pin as -I can get, not an absolute one: perl
# expands -Idir into dir/$version and dir/$archname AHEAD of dir itself when
# those exist. Reaching a different Watcher.pm through that would take a copy
# inside an arch or version subdirectory of the loaded-from directory, which is
# a broken install for a pure-perl module.
#
# @INC entries may be coderefs, arrayrefs or objects (@INC hooks); those cannot
# be expressed as -I and are dropped. If the module itself came from such a hook
# there is no directory to derive, and the filtered @INC is all we can offer.
#
# -I rather than PERL5LIB: higher precedence, explicit, and this distribution
# deliberately BLANKS PERL5LIB elsewhere (see the MySQLCom and MariaDB drivers)
# so vendor scripts cannot load application modules.
sub _watcher_inc_args {
    # $LOADED_FROM was resolved at load time (see its definition): resolving it
    # here instead would resolve a relative %INC value against whatever the cwd
    # has since become, which is the whole hazard. Passing a root explicitly is
    # for tests, which cannot otherwise reach a value fixed at load time.
    my ($root) = @_ ? @_ : ($LOADED_FROM);

    my @dirs;
    push @dirs => $root if defined $root;

    push @dirs => grep { !ref($_) && defined($_) && length($_) } @INC;

    # The remaining entries are resolved here, best effort. A relative one is
    # ambiguous by nature -- perl resolved it against the cwd in force when the
    # module that needed it was required, which is not knowable now -- but the
    # current cwd is a better guess than handing the watcher a relative path to
    # re-resolve in a process whose cwd it does not control. Getting one of
    # these wrong costs the watcher a module it cannot find, which fails
    # loudly; getting $LOADED_FROM wrong is silent, which is why that one is
    # pinned at load time rather than guessed here.
    #
    # An entry that does not resolve (abs_path returns undef for a nonexistent
    # path) is forwarded as it stands: there is nothing better to say about it,
    # and dropping it could remove a directory that appears later.
    my (@out, %seen);
    for my $dir (@dirs) {
        my $abs = abs_path($dir);
        $dir = $abs if defined($abs) && length($abs);
        next if $seen{$dir}++;
        push @out => $dir;
    }

    return map {"-I$_"} @out;
}

sub watch {
    my $self = shift;
    my ($wh) = @_;

    $0 = 'db-quick-watcher';

    my $kill = '';
    my $hup = 0;
    local $SIG{TERM} = sub { $kill = 'TERM' };
    local $SIG{INT}  = sub { $kill = 'INT' };
    local $SIG{USR1} = sub { $kill = 'FAST_TERM' };
    local $SIG{HUP} = sub { $hup = 1 };

    # Take ownership of child reaping before spawning the server. This process
    # inherited the application's SIGCHLD disposition across the double fork,
    # and a disposition of IGNORE makes the KERNEL reap the server the moment it
    # exits -- behind our back and before _reap_server can ever see it. The
    # consequences are not subtle: no exit status is recorded, so start() cannot
    # fail fast and burns the whole QDB_START_TIMEOUT reporting only "not
    # running"; and the watch loop never latches already_reaped, so teardown
    # still takes the kill path against a pid that no longer exists (and which
    # the OS is free to have recycled).
    #
    # What this protects is specifically the PRE-EXEC window: spawn() forks the
    # server a few statements above the exec, and until that exec this process
    # is still carrying whatever disposition it inherited. A server that dies in
    # that window -- an exec failure in run_command's child, say, which exits
    # almost immediately -- would be auto-reaped and lost.
    #
    # It is deliberately not relied on afterwards: perl resets SIGCHLD to its
    # default at interpreter startup, so the re-exec'd _do_watch would have a
    # sane disposition regardless (measured; SIGUSR1, by contrast, really is
    # preserved across exec, which is why the block/unblock dance elsewhere in
    # this file is needed and this is not). Correctness should not rest on that
    # detail of perl's startup, hence setting it explicitly here.
    #
    # DEFAULT rather than a handler: this process must reap the server itself,
    # in _reap_server and in the teardown kill paths.
    local $SIG{CHLD} = 'DEFAULT';

    my $start_pid = $$;
    my $pid = $self->spawn();
    print $wh "$pid\n";
    close($wh);

    my $mpid = $self->{+MASTER_PID};
    my $spid = $self->{+SERVER_PID} or die "No server pid";

    my $ddir = $self->{+DATA_DIR};
    my $ssig = $self->{+DB}->stop_sig // 'TERM';
    my $fsig = $self->{+DB}->fast_stop_sig // 'KILL';
    my $delete_data = $self->{+DB}->should_cleanup ? 1 : 0;
    my $owner_kill  = $delete_data && $self->{+DB}->fast_destroy
        ? 'FAST_TERM'
        : 'TERM';

    # Block (rather than ignore) every teardown signal across the exec. A
    # blocked signal stays *pending* instead of being discarded, so a stop(),
    # eliminate(), or fast_eliminate() that races server startup -- arriving
    # after the socket is up (so the caller's start() has returned) but before
    # _do_watch has installed its handlers -- is not lost: _do_watch unblocks
    # them once the handlers are in place and a pending one fires immediately.
    #
    # SIGTERM/SIGINT used to be SIG_IGN'd here instead, on the wrong belief
    # that an ignored signal is "held" across exec -- it is DISCARDED. A
    # stop() landing in the exec window (perl startup + module load in the
    # fresh watcher) was silently dropped, the watcher never learned it should
    # stop, and the caller's wait() eventually gave up and killed the watcher,
    # orphaning a still-running server whose data dir stayed locked. The
    # build-then-immediately-stop pattern (DBIx::QuickDB::Pool) hit that
    # window constantly.
    POSIX::sigprocmask(POSIX::SIG_BLOCK(), POSIX::SigSet->new(POSIX::SIGUSR1(), POSIX::SIGINT(), POSIX::SIGTERM()));

    exec(
        $^X, _watcher_inc_args(),

        '-e' => "require DBIx::QuickDB::Watcher; DBIx::QuickDB::Watcher->_do_watch()",

        master_pid  => $mpid,
        data_dir    => $ddir,
        server_pid  => $spid,
        signal      => $ssig,
        fast_signal => $fsig,
        delete_data => $delete_data,
        owner_kill  => $owner_kill,
        kill        => $kill,
        hup         => $hup,
    );
}

sub _do_watch {
    my $class = shift;

    $0 = 'db-quick-watcher';

    my %params = @ARGV;

    my $kill = $params{kill} // '';
    my $hup  = $params{hup}  // 0;
    local $SIG{TERM} = sub { $kill = 'TERM' };
    local $SIG{INT}  = sub { $kill = 'INT' };
    local $SIG{USR1} = sub { $kill = 'FAST_TERM' };
    local $SIG{HUP}  = sub { $hup  = 1 };

    # watch() blocked the teardown signals before exec so a stop/eliminate/
    # fast_eliminate racing startup stays pending rather than being discarded.
    # Now that the handlers above are installed, unblock them -- any pending
    # teardown fires here and sets $kill before we enter the watch loop.
    POSIX::sigprocmask(POSIX::SIG_UNBLOCK(), POSIX::SigSet->new(POSIX::SIGUSR1(), POSIX::SIGINT(), POSIX::SIGTERM()));

    my $blah;
    close(STDIN);
    open(STDIN, '<', \$blah) or warn "$!";

    my $master_pid  = $params{master_pid} or die "No master pid provided";
    my $server_pid  = $params{server_pid} or die "No server pid provided";
    my $data_dir    = $params{data_dir}   or die "No data dir provided";
    my $signal      = $params{signal} // 'TERM';
    my $fast_signal = $params{fast_signal} // 'KILL';
    my $delete_data = $params{delete_data} // 0;
    my $owner_kill  = $params{owner_kill} // 'TERM';

    my $reaped = 0;
    my $hupped = 0;
    while (!$kill) {
        if ($hup && !$hupped) {
            close(STDOUT);
            open(STDOUT, '>', \$blah) or warn "$!";
            close(STDERR);
            open(STDERR, '>', \$blah) or warn "$!";
            $hupped = 1;
        }

        sleep 0.1;

        # Reap the server. It is our child (exec preserved the relationship),
        # and nothing else reaps it, so a server that dies on its own -- most
        # importantly one that crashes during startup -- otherwise lingers as a
        # ZOMBIE for as long as this watcher lives. kill(0) succeeds on a zombie,
        # so the owner's start() saw "alive" for a server that had already
        # aborted, and burned the whole start timeout instead of failing in the
        # ~100ms the server actually took to die.
        #
        # Record the status where the owner can read it: start() runs in a
        # process that is NOT the server's parent, so it cannot waitpid, and
        # kill(0) is precisely what is broken here.
        #
        # Keep watching afterwards rather than exiting. Leaving the loop runs
        # _watcher_terminate, which removes the data dir when delete_data is set
        # -- destroying the error log and the launch log that start() is about to
        # read for its failure message.
        $reaped ||= $class->_reap_server($server_pid, $data_dir);

        next if kill(0, $master_pid);
        $kill = $owner_kill;
    }

    unless (eval { $class->_watcher_terminate(send_sig => $signal, fast_sig => $fast_signal, got_sig => $kill, pid => $server_pid, dir => $data_dir, delete_data => $delete_data, already_reaped => $reaped); 1 }) {
        # warn $err, not $@: entering an eval BLOCK clears $@, so the inner
        # warn always printed "Warning: something's wrong" and every teardown
        # failure reached the operator with its message stripped off. The eval
        # is only here so a warn that itself dies cannot stop the _exit.
        my $err = $@;
        eval { warn $err };
        POSIX::_exit(1);
    }

    POSIX::_exit(0);
}

# Where the watcher leaves the server's wait status for the owning process.
# Lives in the instance dir because that is the only channel the two share: the
# watcher is detached and the owner is not the server's parent.
sub server_exit_status_file {
    my $class = shift;
    my ($dir) = @_;
    return "$dir/server-exit-status";
}

# Non-blocking reap. Returns true once the server has been collected, false
# while it is still running. Never dies: this runs inside the watch loop, and a
# failure to record the status must not take the watcher down and orphan a
# server.
sub _reap_server {
    my $class = shift;
    my ($pid, $dir) = @_;

    my ($got, $status);
    {
        local $?;
        $got    = waitpid($pid, WNOHANG);
        $status = $?;
    }

    # Report collected ONLY for a real reap ($got > 0, which for a targeted
    # waitpid means $got == $pid). 0 means the server is still running.
    #
    # Negative is ECHILD: there is no child to wait on, and we cannot tell WHY.
    # It covers "died and the kernel auto-reaped it" (which watch() now guards
    # against by taking SIGCHLD back to DEFAULT before spawning, though this
    # code must not assume that succeeded) but equally "this pid was never our
    # child" or "something else already collected it". We get no
    # status out of it either way, so claiming the server was collected would be
    # asserting more than we know -- and teardown keys off that claim to decide
    # whether it may skip the kill. Report not-collected instead, which leaves
    # the kill path behaving exactly as it did before this reaping existed.
    return 0 unless $got > 0;

    my $file = $class->server_exit_status_file($dir);
    if (open(my $fh, '>', $file)) {
        print $fh "$status\n";
        close($fh);
    }

    return 1;
}

sub spawn {
    my $self = shift;

    croak "Extra spawn" if $self->{+SERVER_PID};

    my $db   = $self->{+DB};
    my $args = $self->{+ARGS} || [];

    my $init_pid = $$;
    my ($pid, $log_file) = $db->run_command([$db->start_command, @$args], {no_wait => 1, log_file => $self->{+LOG_FILE}});
    $self->{+SERVER_PID} = $pid;
    $self->{+LOG_FILE}   = $log_file;

    return $pid;
}

sub _watcher_terminate {
    my $class = shift;
    my %params = @_;

    my $pid = $params{pid} or die "No pid";
    my $dir = $params{dir} or die "No dir";

    my $got_sig  = $params{got_sig};
    my $send_sig = $params{send_sig} // $got_sig // 'TERM';

    # The watch loop may already have reaped the server (it died on its own).
    # Both kill paths below would then misbehave: _watcher_kill opens with
    # "kill($sig, $pid) or die", and a reaped pid cannot be signalled, so every
    # stop() and eliminate() on such a database would start throwing "Could not
    # send kill signal" -- and _watcher_kill_fast would go on to die "Something
    # else reaped our process" when waitpid returned -1.
    #
    # Worse than a spurious die: a reaped pid is free for the OS to recycle, so
    # signalling it can land on an unrelated process -- the same pid-reuse hazard
    # documented above stop() for the watcher pid. Skip straight to data-dir
    # cleanup, which is all that is left to do.
    my $reaped = $params{already_reaped};

    # fast_eliminate(): kill the server immediately with its fast-stop signal
    # (SIGKILL by default, or a clean immediate-shutdown signal the driver picks
    # to avoid leaking OS resources), reap it, drop the data dir. No graceful
    # shutdown -- the data dir is disposable so its integrity does not matter.
    # Used only for clones being deleted.
    if ($got_sig && $got_sig eq 'FAST_TERM') {
        $class->_watcher_kill_fast($pid, $params{fast_sig}) unless $reaped;

        # Ignore errors here. eval because File::Path hard-dies (not routed
        # through the 'error' handler) if the owner process deletes this same
        # tree concurrently; deletion is idempotent best-effort.
        my $err = [];
        eval { remove_tree($dir, {safe => 1, error => \$err}) }
            if $params{delete_data} && -d $dir;

        return;
    }

    $class->_watcher_kill($send_sig, $pid, $params{fast_sig}) unless $reaped;

    if ($params{delete_data} && $got_sig && $got_sig eq 'TERM') {
        # Ignore errors here (eval: see FAST_TERM above).
        my $err = [];
        eval { remove_tree($dir, {safe => 1, error => \$err}) } if -d $dir;
    }
}

sub _watcher_kill_fast {
    my $class = shift;
    my ($pid, $sig) = @_;

    $sig ||= 'KILL';

    kill($sig, $pid) or return;

    # Reap the server. With SIGKILL this resolves almost immediately. With a
    # clean immediate-shutdown signal (e.g. PostgreSQL's SIGQUIT, chosen so the
    # postmaster releases its SysV semaphores instead of leaking them) the
    # server needs a moment to abort its backends and exit; give it a short
    # window, then escalate to SIGKILL so teardown always completes even if that
    # signal is caught and ignored. After SIGKILL we block on the reap: SIGKILL
    # cannot be ignored, so the only thing that can delay the zombie appearing is
    # transient (kernel delivery, brief uninterruptible IO), and racing a fixed
    # deadline against it only produces a spurious "PID refused to exit" on a
    # loaded host.
    my $escalated = $sig eq 'KILL';
    my ($check, $exit);
    my $start = time;

    until ($check) {
        local $?;

        if ($escalated) {
            $check = waitpid($pid, 0);
            $exit  = $?;
            last;
        }

        $check = waitpid($pid, WNOHANG);
        $exit = $?;
        last if $check;

        if (time - $start > 2) {
            kill('KILL', $pid);
            $escalated = 1;
        }

        sleep 0.01;
    }

    die "PID refused to exit after fast kill" unless $check;
    die "Something else reaped our process" if $check < 0;
    die "Reaped the wrong process '$check' instead of '$pid'" if $pid != $check;

    return;
}

# Seconds a graceful stop may take before the watcher escalates (and before
# wait() starts worrying). The default must comfortably exceed a NORMAL clean
# shutdown on a loaded host: MySQL 8's InnoDB shutdown and PostgreSQL's
# shutdown checkpoint both routinely take more than the old default of 4s
# under a parallel test load, which made escalation (and its warning, and for
# MySQL a straight SIGKILL plus crash recovery on the next clone start) the
# common case rather than the pathological one. Historically this was kept
# small because wedged shutdowns "never finish no matter how long we wait" --
# that wedge was stop() signals being lost across the watcher exec, fixed by
# blocking them; real shutdowns do finish.
sub _stop_grace {
    my $grace = $ENV{QDB_STOP_GRACE};
    $grace = 30 unless defined($grace) && $grace =~ /^\d+$/ && $grace > 0;
    return $grace;
}

sub _watcher_kill {
    my $class = shift;
    my ($sig, $pid, $fast_sig) = @_;

    $fast_sig ||= 'KILL';

    # A vanished server is not an error here, it is the job already being done.
    # Dying instead propagates out of _do_watch, which exits(1) WITHOUT running
    # the data-dir removal below it -- so the disposable directory leaks. That
    # is reachable whenever something outside this process collected the server
    # (an inherited SIGCHLD => IGNORE auto-reap, say), and it leaked on master
    # too. Only ESRCH is forgiven: any other failure (EPERM, notably, which
    # would mean the pid now belongs to someone else) still dies rather than
    # pretending the server is gone.
    unless (kill($sig, $pid)) {
        my $err = $!;

        # ESRCH: already gone, which is the job done. Return so the caller
        # proceeds to the data-dir removal.
        return if $err == ESRCH;

        # Anything else (EPERM, meaning the pid now belongs to someone else)
        # leaves us unable to either signal or reap it. Say so loudly, but still
        # return rather than die: dying here unwinds out of _do_watch before the
        # removal below it and LEAKS the disposable directory, which is the very
        # failure the ESRCH case above was added to stop. A warning plus a
        # cleaned-up directory beats a silent leak with a stack trace.
        warn "Could not signal server pid $pid: $err";
        return;
    }

    # How long to wait for a graceful shutdown before escalating, and how much
    # longer before giving up entirely. Keep this generous: a slow or loaded
    # host (e.g. a CPAN smoke box) can need well over a few seconds to finish
    # PostgreSQL's shutdown checkpoint. A premature hard kill leaves the data dir
    # in a crash-recovery state, and a clone of that dir then replays WAL on
    # first start, jumping SERIAL sequences forward by SEQ_LOG_VALS (32) --
    # silently corrupting cloned databases. Tunable via QDB_STOP_GRACE.
    my $kill_after = _stop_grace();

    # Two-stage escalation once the graceful signal has not stopped the server by
    # $kill_after. First send the driver's fast-stop signal -- an immediate but
    # *clean* shutdown (e.g. PostgreSQL SIGQUIT) that still lets the server run
    # its exit cleanup and RELEASE OS resources such as SysV semaphores. Only if
    # that is also ignored do we SIGKILL. Going straight to SIGKILL here would
    # orphan those semaphores permanently -- the data dir is about to be deleted
    # so no future server reuses the IPC key -- and a suite that kills many
    # servers this way exhausts the host's SEMMNI/SEMMNS limits. When the driver
    # leaves fast_stop_sig at its 'KILL' default both stages are SIGKILL, which
    # is harmless.
    my $step    = $kill_after > 1 ? int($kill_after / 2) : 1;
    my $fast_at = $kill_after;
    my $kill_at = $fast_at + $step;

    my ($check, $exit, $sent_fast, $sent_kill);
    my $start = time;
    until ($check) {
        local $?;
        my $delta = time - $start;

        if ($delta >= $fast_at && !$sent_fast) {
            warn "Server taking too long to shut down, sending SIG$fast_sig";
            kill($fast_sig, $pid);
            $sent_fast = 1;
        }

        if ($delta >= $kill_at && !$sent_kill) {
            warn "Server still running, sending SIGKILL" unless $fast_sig eq 'KILL';
            kill('KILL', $pid);
            $sent_kill = 1;
        }

        # SIGKILL cannot be caught or ignored, so the server WILL terminate and
        # become reapable -- block until it does instead of racing a wall-clock
        # deadline. The old give-up window shrank with QDB_STOP_GRACE (only ~1s
        # at grace=1) and a loaded host could take longer than that just to
        # deliver the kill and surface the zombie, tripping a spurious "PID
        # refused to exit". A normal reap returns in well under a second, so the
        # blocking wait still finishes inside Driver::stop's 2*grace+2 wait()
        # budget and the watcher is not killed mid-reap.
        if ($sent_kill) {
            $check = waitpid($pid, 0);
            $exit  = $?;
            last;
        }

        $check = waitpid($pid, WNOHANG);
        $exit = $?;

        last if $check;

        sleep 0.1;
    }

    die "PID refused to exit" unless $check;
    die "Something else reaped our process" if $check < 0;
    die "Reaped the wrong process '$check' instead of '$pid'" if $pid != $check;

    return;
}

# stop(), eliminate(), and detach() each signal the watcher process by pid. Once
# ANY terminal teardown has been initiated, the watcher is exiting (or already
# gone) and the OS may recycle its pid to an unrelated process -- notably a
# sibling database's postmaster. A second signal would then land on the wrong
# process and shut down a live server out from under its owner. So once a stop
# or eliminate has been sent, never signal this pid again. (Data-dir cleanup for
# a stopped database is handled by Driver::DESTROY, not by a second signal.)
sub stop {
    my $self = shift;
    return if $self->{+STOPPED}++ || $self->{+ELIMINATED};
    my $pid = $self->{+WATCHER_PID} or return;
    kill('INT', $pid);
}

sub eliminate {
    my $self = shift;
    return if $self->{+ELIMINATED}++ || $self->{+STOPPED};
    my $pid = $self->{+WATCHER_PID} or return;
    kill('TERM', $pid);
}

# Like eliminate(), but the watcher kills the server immediately with the
# driver's fast_stop_sig (SIGKILL by default, or a clean immediate-shutdown
# signal) rather than attempting a graceful shutdown. Sets ELIMINATED so the
# normal teardown signals are never also sent to this (possibly
# soon-to-be-recycled) pid.
sub fast_eliminate {
    my $self = shift;
    return if $self->{+ELIMINATED}++ || $self->{+STOPPED};
    my $pid = $self->{+WATCHER_PID} or return;
    kill('USR1', $pid);
}

sub detach {
    my $self = shift;
    return if $self->{+DETACHED}++;
    return if $self->{+STOPPED} || $self->{+ELIMINATED};
    my $pid = $self->{+WATCHER_PID} or return;
    kill('HUP', $pid);
}

sub wait {
    my $self = shift;
    my $pid = $self->{+WATCHER_PID} or return;

    # Give the watcher long enough to finish a graceful shutdown. The watcher
    # escalates to SIGKILL on the server after QDB_STOP_GRACE and then BLOCKS
    # until the server is reaped, so this must outlast the watcher's own
    # escalation schedule (grace + grace/2, plus slack).
    my $timeout = _stop_grace() * 2 + 2;

    # A watcher that outlives $timeout is almost never hung -- the usual
    # cause is a server the kernel has not been able to kill yet (e.g. stuck
    # in disk-sleep under heavy I/O), with the watcher dutifully blocking on
    # the post-SIGKILL reap. Killing the watcher at that point orphans a
    # still-alive server, so stop() would return "success" while the data dir
    # is locked by a live postmaster/mysqld and the next start on that dir
    # fails on the stale lock file. So past $timeout we only warn, keep
    # waiting on a much longer leash, and SIGKILL the watcher purely as a
    # last resort. Tunable via QDB_STOP_LEASH (extra seconds past $timeout).
    my $extra = $ENV{QDB_STOP_LEASH};
    $extra = 60 unless defined($extra) && $extra =~ /^\d+$/ && $extra > 0;
    my $leash = $timeout + $extra;

    my ($warned, $nuked);
    my $start = time;
    while(kill(0, $pid)) {
        my $waited = time - $start;

        if ($waited > $timeout && !$warned++) {
            warn "Watcher (pid $pid) did not finish within ${timeout}s; the server is probably stuck mid-shutdown, waiting up to ${extra}s longer for it to die";
        }

        if ($waited > $leash && !$nuked++) {
            warn "Watcher (pid $pid) still running after ${leash}s, killing it; the server may survive as an orphan";
            kill('KILL', $pid);
            $start = time;    # from here just wait for the SIGKILL to land
        }

        sleep 0.02;
    }

    # The watcher has exited; forget its pid so no later teardown signal (e.g.
    # from DESTROY) can land on a recycled pid now owned by another process.
    delete $self->{+WATCHER_PID};

    # A voluntary watcher exit guarantees the server was reaped first, but the
    # watcher can also die abnormally (or we just SIGKILLed it above), leaving
    # the server alive. Verify with a read-only kill(0) probe -- NEVER send
    # the server pid a real signal here: the pid may already be recycled to an
    # unrelated process (the pid-reuse hazard the watcher teardown guards
    # against), so a false "alive" can only cost a bounded wait and a warning,
    # never a wrong-process kill. In the normal case the server is long dead
    # and this costs a single failed kill(0).
    # Skip the probe entirely once we can prove the server was already reaped,
    # because then $spid may have been RECYCLED to an unrelated process and
    # kill(0) would report a false "alive" -- stalling here for the full
    # $timeout and emitting a misleading warning on every teardown.
    #
    # That window used to be milliseconds wide (the server was reaped in
    # _watcher_terminate, immediately before the watcher exited). Now the watch
    # loop reaps a server that dies on its own, which can be minutes earlier,
    # so the window is wide enough to matter on a busy host.
    #
    # Two independent proofs that the server was reaped. Either suffices, and
    # they establish it by different routes: a recorded exit status means the
    # WATCH LOOP reaped it (possibly long before the watcher exited), while a
    # missing data dir means _watcher_terminate ran to completion, since removal
    # happens only after the kill and reap. Neither holds when the watcher died
    # abnormally -- which is precisely the case the probe exists for, so it
    # still runs there.
    my $reaped_dir = $self->{+DATA_DIR};
    my $known_dead
        = $reaped_dir
        && (!-d $reaped_dir || -f $self->server_exit_status_file($reaped_dir));

    if (!$known_dead and my $spid = $self->{+SERVER_PID}) {
        my $sstart = time;
        while (kill(0, $spid)) {
            if (time - $sstart > $timeout) {
                warn "Server (pid $spid) still appears to be alive after its watcher exited; its data dir may still be locked";
                last;
            }
            sleep 0.02;
        }
    }
}

sub DESTROY {
    my $self = shift;

    if ($self->{+MASTER_PID} == $$) {
        $self->eliminate;
        $self->wait;
    }
    else {
        unlink($self->{+LOG_FILE}) if $self->{+LOG_FILE};
    }
}

1;

__END__

=pod

=encoding UTF-8

=head1 NAME

DBIx::QuickDB::Watcher - Daemon that sits between main process and the server.

=head1 DESCRIPTION

When a database is spun up a 'db-quick-watcher' process is started. This
process has 1 job: Make sure cleanup happens. This process is a daemon
completely disconnected from the process that requested the database, and the
db-server is a process under it.

If this process detects that your main process goes away (exited, killed, etc)
this process will kill the database server and delete the data dir, then exit.

The main process can also send signals to this one to make it stop, clean up,
etc.

=head1 SIGNALS

=over 4

=item SIGINT - Stop the server, but do not delete the data

This will stop the server, but keep the data dir intact.

=item SIGTERM - Stop the server, delete the data

This will stop the server, and if the instance is supposed to be cleaned up
then the data dir will be deleted.

=item SIGUSR1 - Fast eliminate: kill the server immediately, delete the data

Like SIGTERM, but the server is killed straight away with the driver's
C<fast_stop_sig()> (C<SIGKILL> by default, or a clean immediate-shutdown signal
the driver picks to avoid leaking OS resources) instead of being given a chance
to shut down gracefully, then reaped -- escalating to C<SIGKILL> if it does not
exit promptly -- then the data dir is removed. Used for disposable clones being
deleted (see L<DBIx::QuickDB::Driver/destroy_quietly>). The watcher blocks this
signal across its startup C<exec> so a fast-eliminate that races server startup
stays pending rather than being lost.

=item SIGHUP - Do not report errors

This will tell the daemon not to report when the server exits badly. This is
mainly used for garbage collection purposes.

=back

=head1 SOURCE

The source code repository for DBIx-QuickDB can be found at
F<https://github.com/exodist/DBIx-QuickDB/>.

=head1 MAINTAINERS

=over 4

=item Chad Granum E<lt>exodist@cpan.orgE<gt>

=back

=head1 AUTHORS

=over 4

=item Chad Granum E<lt>exodist@cpan.orgE<gt>

=back

=head1 COPYRIGHT

Copyright 2020 Chad Granum E<lt>exodist7@gmail.comE<gt>.

This program is free software; you can redistribute it and/or
modify it under the same terms as Perl itself.

See F<http://dev.perl.org/licenses/>

=cut
