use strict;
use warnings;

use Test2::V0;
use POSIX();
use File::Temp qw/tempdir/;
use File::Path qw/make_path/;
use Cwd qw/abs_path/;

# clone_dir's rsync path used to die with "rsync returned 5888" -- the raw wait
# status, with no exit code, no signal, no paths and no stderr -- and never
# retried. Exit 23 ("partial transfer due to error") is what two concurrent
# rsyncs into one destination produce, so it is now retried a bounded number of
# times, and every failure reports something an operator can act on.
#
# Util.pm resolves rsync via can_run() in a BEGIN block, so the only way to
# substitute a fake one is to put it on $PATH in a CHILD process that has not
# yet loaded the module.

plan skip_all => "Requires a POSIX shell for the fake rsync" if $^O eq 'MSWin32';

# By contents, not by the name 'lib': a bare -d 'lib' also matches t/lib when the
# cwd is t/, and the child would then be handed a -I with no DBIx::QuickDB::Util
# in it.
my ($libdir) = map { abs_path($_) } grep { -f "$_/DBIx/QuickDB/Util.pm" } qw{lib ../lib};
plan skip_all => "Cannot locate the distribution's lib/ directory" unless $libdir && -d $libdir;

my $tmp = tempdir(CLEANUP => 1);
my $bin = "$tmp/bin";
make_path($bin);
make_path("$tmp/src");
make_path("$tmp/dest");

open(my $srcfh, '>', "$tmp/src/afile") or die "Could not write source file: $!";
print $srcfh "content\n";
close($srcfh);

# A fake rsync that records each invocation and exits with $FAKE_RSYNC_EXIT.
# When FAKE_RSYNC_OK_AFTER is set it succeeds once that many calls have been
# made, which models a genuinely transient failure that a retry recovers from.
open(my $fh, '>', "$bin/rsync") or die "Could not write fake rsync: $!";
# Each call's stderr names its own call number. That matters: with an identical
# string on every call, an assertion that "the die message carries rsync's
# stderr" is equally satisfied by the retry WARNING's copy of it, so deleting
# the stderr from the failure message would not fail any test. Distinct text per
# call ties each assertion to the component that must have produced it.
print $fh <<'SH';
#!/bin/sh
echo "call" >> "$FAKE_RSYNC_LOG"
calls=$(wc -l < "$FAKE_RSYNC_LOG" | tr -d ' \t')
echo "fake rsync: simulated failure on call $calls" >&2
if [ -n "$FAKE_RSYNC_OK_AFTER" ] && [ "$calls" -ge "$FAKE_RSYNC_OK_AFTER" ]; then
    exit 0
fi
exit "$FAKE_RSYNC_EXIT"
SH
close($fh);
chmod(0755, "$bin/rsync") or die "Could not chmod fake rsync: $!";

# The whole file depends on running a script out of the temp dir, which a TMPDIR
# mounted noexec forbids -- a common hardening setting, and common for a
# container's --tmpfs /tmp. The mode bits still say executable there, so -x is no
# help; only trying it tells us. Skip rather than report the resulting
# "could not execute (Permission denied)" as though the retry logic were broken.
{
    local $ENV{FAKE_RSYNC_LOG}  = "$tmp/probe-log";
    local $ENV{FAKE_RSYNC_EXIT} = 0;

    my $pid = fork();
    die "Could not fork: $!" unless defined $pid;

    unless ($pid) {
        # Quiet: the probe is allowed to fail, and both the stub's own stderr
        # and perl's "Can't exec" warning would otherwise land in the TAP
        # stream ahead of the skip.
        open(STDOUT, '>', '/dev/null');
        open(STDERR, '>', '/dev/null');
        no warnings 'exec';

        # The BLOCK form, so this never reaches /bin/sh. A single-argument exec
        # of a string containing a shell metacharacter -- which $bin does
        # whenever TMPDIR holds a space or a quote -- makes perl run it through
        # the shell, the probe then fails for that reason rather than noexec,
        # and the whole file is skipped with an explanation that is simply
        # false. A green run with this file's guards silently disabled is worse
        # than a failure, and it would have reintroduced in the deciding step
        # the very shell this test stopped using everywhere else.
        exec {"$bin/rsync"} "$bin/rsync";
        POSIX::_exit(127);
    }

    waitpid($pid, 0);

    plan skip_all => "Cannot execute a script from the temp dir (noexec TMPDIR?)" if $?;
}

# Run a child perl with its stderr merged into stdout, and WITHOUT a shell.
#
# These used to be backticks with the paths interpolated into single-quoted
# shell words. Quoting is not enough: a build directory, TMPDIR or $^X
# containing a single quote closes the quote and the command is mis-parsed --
# reproduced with a directory named "qu'ote". The list form of exec never
# involves /bin/sh at all, so no character in any path can change how the
# command is read.
sub run_perl {
    my (@args) = @_;

    my $pid = open(my $fh, '-|');
    die "Could not fork: $!" unless defined $pid;

    unless ($pid) {
        open(STDERR, '>&', \*STDOUT);
        exec($^X, @args);
        die "Could not exec $^X: $!";
    }

    my $out = do { local $/; <$fh> };
    close($fh);

    return defined($out) ? $out : '';
}

# Run clone_dir in a child whose PATH finds the fake rsync first. Returns
# ($stdout_plus_stderr, $call_count).
sub run_clone {
    my (%params) = @_;

    my $log = "$tmp/calls-$params{tag}";
    unlink($log);

    my $script = 'require DBIx::QuickDB::Util; '
        . 'DBIx::QuickDB::Util::clone_dir($ARGV[0], $ARGV[1]); '
        . 'print "CLONE_OK\n";';

    local $ENV{FAKE_RSYNC_EXIT}     = $params{exit};
    local $ENV{FAKE_RSYNC_LOG}      = $log;
    local $ENV{FAKE_RSYNC_OK_AFTER} = $params{ok_after} // '';
    local $ENV{PATH}                = "$bin:$ENV{PATH}";

    my $out = run_perl("-I$libdir", '-e', $script, "$tmp/src", "$tmp/dest");

    my $count = 0;
    if (open(my $lfh, '<', $log)) {
        $count++ while <$lfh>;
        close($lfh);
    }

    return ($out, $count);
}

subtest exit_23_is_retried_and_reported => sub {
    # One run covers both the retry count and the message: driving the full
    # 3-attempt path costs a child perl plus the backoff sleeps, and this suite
    # is already CPU-saturated at -j16 -- spending that twice measurably
    # increased contention elsewhere.
    my ($out, $count) = run_clone(exit => 23, tag => 'e23');

    is($count, 3, "Exit 23 was retried up to the bounded limit (3 attempts total)");
    unlike($out, qr/CLONE_OK/, "clone_dir died rather than reporting success");

    like($out, qr/exited 23/, "Reports the DECODED exit code, not a raw wait status");
    unlike($out, qr/returned 5888/, "Does not report the raw wait status");
    like($out, qr/\Q$tmp\E\/src/, "Names the source path");
    like($out, qr/\Q$tmp\E\/dest/, "Names the destination path");

    # Specifically the FINAL attempt's stderr, which only the die message can
    # carry: the retry warnings cover calls 1 and 2 and stop before the last.
    like($out, qr/simulated failure on call 3/, "The failure message includes the failing attempt's rsync stderr");
};

subtest recovered_retry_is_not_silent => sub {
    # A retry that succeeds must still say what happened. Without the retry this
    # same event died loudly with rsync's stderr in front of the operator, so
    # recovering silently would trade a noisy failure for an invisible one --
    # and a partial transfer is exactly the symptom of the destination-collision
    # bug this branch exists to fix.
    my ($out, $count) = run_clone(exit => 23, ok_after => 2, tag => 'recover');

    is($count, 2, "Succeeded on the second attempt");
    like($out, qr/CLONE_OK/, "clone_dir returned normally after recovering");
    like($out, qr/on attempt 1 of 3, retrying/, "Warned that an attempt failed and was retried");
    like($out, qr/exited 23 \(partial transfer\)/, "The warning names the decoded failure");

    # Call 1's text specifically. Call 2 succeeded, and its stderr reaches $out
    # by the success path's pass-through, so asserting on a call-agnostic string
    # would pass even with the warning's stderr removed.
    like($out, qr/simulated failure on call 1/, "The warning carries the FAILED attempt's stderr");
};

subtest closed_stderr_still_copies => sub {
    # Capturing stderr must never cost the copy itself. A caller that has CLOSED
    # STDERR outright -- a daemonizer closing inherited descriptors -- makes the
    # save-dup of fd 2 fail with EBADF, and such a caller copied perfectly well
    # before any of this capture existed. Uses the real rsync deliberately: this
    # is about the capture plumbing, not the retry logic.
    my $dest = "$tmp/dest-closed";

    my $script = 'require DBIx::QuickDB::Util; close(STDERR);'
        . ' my $ok = eval { DBIx::QuickDB::Util::clone_dir($ARGV[0], $ARGV[1]); 1 };'
        . ' my $e = $@; open(STDERR, ">&", \*STDOUT);'
        . ' print $ok ? "COPY_OK\n" : "COPY_DIED: $e\n";';

    my $out = run_perl("-I$libdir", '-e', $script, "$tmp/src", $dest);

    like($out, qr/COPY_OK/, "clone_dir still copies when the caller has closed STDERR");
    ok(-f "$dest/afile", "The file really was copied");
};

subtest non_retryable_exit_fails_immediately => sub {
    # 12 is a protocol error, and 24 ("vanished source files") means the source
    # is gone -- neither is fixed by trying again.
    my ($out, $count) = run_clone(exit => 12, tag => 'e12');
    is($count, 1, "A non-retryable exit code is attempted exactly once");
    like($out, qr/exited 12/, "Still reports the decoded exit code");

    my ($out24, $count24) = run_clone(exit => 24, tag => 'e24');
    is($count24, 1, "Exit 24 is not retried");
    like($out24, qr/exited 24/, "Reports exit 24");
};

subtest success_is_not_retried => sub {
    my ($out, $count) = run_clone(exit => 0, tag => 'ok');

    is($count, 1, "A successful rsync runs exactly once");
    like($out, qr/CLONE_OK/, "clone_dir returned normally");
    like($out, qr/simulated failure/, "Captured stderr is still passed through on success");
};

done_testing;
