use strict;
use warnings;

use Test2::V0;
use File::Temp qw/tempdir/;
use File::Path qw/make_path/;
use Cwd qw/abs_path/;

use DBIx::QuickDB::Watcher;

# The watcher re-execs itself and must load the SAME DBIx::QuickDB::Watcher as
# the process that spawned it. It used to pass a hardcoded, relative '-Ilib',
# added unconditionally regardless of how the parent had actually resolved the
# module -- so any process whose CWD happened to contain
# lib/DBIx/QuickDB/Watcher.pm silently ran a DIFFERENT version of the component
# that owns teardown. It now forwards the parent's own resolution instead.

my $tmp  = tempdir(CLEANUP => 1);
my $root = "$tmp/fakeroot";
make_path("$root/DBIx/QuickDB");

open(my $fh, '>', "$root/DBIx/QuickDB/Watcher.pm") or die "Could not write decoy: $!";
print $fh "1;\n";
close($fh);

subtest loaded_from_dir_comes_first => sub {
    local %INC = (%INC, 'DBIx/QuickDB/Watcher.pm' => "$root/DBIx/QuickDB/Watcher.pm");
    local @INC = ('/nonexistent-alpha', '/nonexistent-beta');

    my @args = DBIx::QuickDB::Watcher::_watcher_inc_args();

    is($args[0], "-I$root", "Directory the module was really loaded from is passed first");
    is(
        \@args,
        ["-I$root", '-I/nonexistent-alpha', '-I/nonexistent-beta'],
        "Followed by the parent's own \@INC, in order",
    );
};

subtest no_hardcoded_relative_lib => sub {
    local %INC = (%INC, 'DBIx/QuickDB/Watcher.pm' => "$root/DBIx/QuickDB/Watcher.pm");
    local @INC = ('/nonexistent-alpha');

    my @args = DBIx::QuickDB::Watcher::_watcher_inc_args();

    # The regression itself: '-Ilib' must never be synthesized. It may only
    # appear when the parent genuinely had 'lib' in @INC (covered below).
    ok(!(grep { $_ eq '-Ilib' } @args), "No hardcoded relative -Ilib is injected");
};

subtest forwards_relative_entries_the_parent_actually_had => sub {
    local %INC = (%INC, 'DBIx/QuickDB/Watcher.pm' => "$root/DBIx/QuickDB/Watcher.pm");
    local @INC = ('lib', '/nonexistent-alpha');

    my @args = DBIx::QuickDB::Watcher::_watcher_inc_args();

    # The watcher inherits the parent's CWD, so a relative entry the parent
    # really used resolves identically there. This is why dropping the
    # hardcoded -Ilib does not break `prove -Ilib`.
    ok((grep { $_ eq '-Ilib' } @args), "A relative entry the parent had is still forwarded");
};

subtest non_string_inc_entries_are_dropped => sub {
    local %INC = (%INC, 'DBIx/QuickDB/Watcher.pm' => "$root/DBIx/QuickDB/Watcher.pm");
    local @INC = (sub { }, ['array', 'hook'], bless({}, 'Some::Hook'), '/nonexistent-alpha');

    my @args = DBIx::QuickDB::Watcher::_watcher_inc_args();

    # @INC hooks cannot be expressed as -I. Passing one stringified would hand
    # the child a garbage path like -ICODE(0x...).
    is(
        \@args,
        ["-I$root", '-I/nonexistent-alpha'],
        "Coderef/arrayref/object \@INC hooks are dropped, not stringified",
    );
};

subtest deduplicates_the_derived_root => sub {
    local %INC = (%INC, 'DBIx/QuickDB/Watcher.pm' => "$root/DBIx/QuickDB/Watcher.pm");
    local @INC = ($root, '/nonexistent-alpha', $root);

    my @args = DBIx::QuickDB::Watcher::_watcher_inc_args();

    is(
        scalar(grep { $_ eq "-I$root" } @args),
        1,
        "The derived root is not repeated when \@INC already contains it",
    );
};

subtest falls_back_when_no_directory_can_be_derived => sub {
    # A module loaded through an @INC hook has no real directory behind it.
    local %INC = (%INC, 'DBIx/QuickDB/Watcher.pm' => '/no/such/path/DBIx/QuickDB/Watcher.pm');
    local @INC = ('/nonexistent-alpha', '/nonexistent-beta');

    my @args = DBIx::QuickDB::Watcher::_watcher_inc_args();

    is(
        \@args,
        ['-I/nonexistent-alpha', '-I/nonexistent-beta'],
        "Falls back to the filtered \@INC alone rather than passing a bogus dir",
    );
};

subtest real_process_resolution => sub {
    # End to end against this process's actual state: every arg must be a real
    # -I of a plain string, and the module we loaded must be reachable.
    my @args = DBIx::QuickDB::Watcher::_watcher_inc_args();

    ok(@args, "Produced some -I arguments");
    ok(!(grep { !m/^-I/ } @args), "Every argument is an -I flag");
    ok(!(grep { m/^-I(CODE|ARRAY|HASH)\(/ } @args), "No stringified refs leaked in");
};

subtest decoy_lib_in_cwd_is_not_loaded => sub {
    # The subtests above cover _watcher_inc_args itself; this covers the thing
    # the bug was actually about -- that watch() USES it. Reverting the exec to
    # a hardcoded '-Ilib' left every subtest above passing.
    #
    # Reproduces the original report: a CWD containing lib/DBIx/QuickDB/Watcher.pm
    # while the real module is loaded from elsewhere. The decoy is a working copy
    # that marks the filesystem when loaded, so a false negative cannot masquerade
    # as a clean teardown.
    return if $^O eq 'MSWin32';    # needs the Unix watcher

    my $real_lib = abs_path('lib');
    my $test_lib = abs_path('t/lib');

    unless ($real_lib && $test_lib && -d $real_lib && -d $test_lib) {
        skip "Cannot locate lib/ and t/lib from this cwd", 2;
        return;
    }

    my $cwd  = tempdir(CLEANUP => 1);
    my $mark = "$cwd/DECOY-WAS-LOADED";
    my $ddir = "$cwd/db";
    make_path("$cwd/lib/DBIx/QuickDB", $ddir);

    my $src = do {
        open(my $in, '<', "$real_lib/DBIx/QuickDB/Watcher.pm") or die "Could not read Watcher.pm: $!";
        local $/;
        <$in>;
    };

    $src =~ s/^(package DBIx::QuickDB::Watcher;)/$1\nBEGIN { if (my \$f = \$ENV{QDB_DECOY_MARKER}) { open(my \$m, '>', \$f) and close(\$m) } }/m
        or die "Could not inject the decoy marker";

    open(my $out, '>', "$cwd/lib/DBIx/QuickDB/Watcher.pm") or die "Could not write decoy: $!";
    print $out $src;
    close($out);

    my $script = join('; ',
        'use QDB::FakeDriver',
        'my $db = QDB::FakeDriver->new(dir => $ARGV[0], exit_code => 0, cleanup => 0, autostart => 0)',
        'eval { $db->start; 1 }',
        'print "CHILD_DONE\n"',
    );

    # Absolute -I only: a relative entry in the parent's @INC would resolve
    # against the child's CWD and reach the decoy legitimately.
    my $got = `cd '$cwd' && QDB_DECOY_MARKER='$mark' QDB_START_TIMEOUT=5 $^X -I'$real_lib' -I'$test_lib' -e '$script' '$ddir' 2>&1`;

    like($got, qr/CHILD_DONE/, "The child ran to completion");
    ok(!-e $mark, "The watcher did NOT load the decoy Watcher.pm sitting in its CWD")
        or diag("Decoy loaded -- watcher is running a different version than its parent.\nChild output:\n$got");
};

done_testing;
