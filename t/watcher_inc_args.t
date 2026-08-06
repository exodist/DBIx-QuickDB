use strict;
use warnings;

use Test2::V0;
use File::Temp qw/tempdir/;
use File::Path qw/make_path/;
use File::Spec();
use Cwd qw/abs_path/;

use DBIx::QuickDB::Watcher;

# The watcher re-execs itself and must load the SAME DBIx::QuickDB::Watcher as
# the process that spawned it. It used to pass a hardcoded, relative '-Ilib',
# added unconditionally regardless of how the parent had actually resolved the
# module -- so any process whose CWD happened to contain
# lib/DBIx/QuickDB/Watcher.pm silently ran a DIFFERENT version of the component
# that owns teardown. It now forwards the parent's own resolution instead.

# Run a child perl in a given directory, with extra env, stderr merged into
# stdout, and WITHOUT a shell.
#
# These used to be backticks of the form `cd '$dir' && VAR='$x' '$^X' ...`.
# Quoting the interpolations is not enough: a build directory, TMPDIR or $^X
# containing a single quote closes the quote and the command is mis-parsed --
# reproduced with a directory named "qu'ote". Forking and using the list form of
# exec removes /bin/sh from the picture entirely, so no character in any path
# can change how the command is read, and the chdir becomes a real chdir rather
# than a shell builtin.
sub run_perl {
    my (%params) = @_;

    my $pid = open(my $fh, '-|');
    die "Could not fork: $!" unless defined $pid;

    unless ($pid) {
        if (my $dir = $params{cwd}) { chdir($dir) or die "Could not chdir to '$dir': $!" }

        my $env = $params{env} || {};
        $ENV{$_} = $env->{$_} for keys %$env;

        open(STDERR, '>&', \*STDOUT);
        exec($^X, @{$params{args}});
        die "Could not exec $^X: $!";
    }

    my $out = do { local $/; <$fh> };
    close($fh);

    return defined($out) ? $out : '';
}

my $tmp  = tempdir(CLEANUP => 1);
my $root = "$tmp/fakeroot";
make_path("$root/DBIx/QuickDB");

open(my $fh, '>', "$root/DBIx/QuickDB/Watcher.pm") or die "Could not write decoy: $!";
print $fh "1;\n";
close($fh);

subtest loaded_from_dir_comes_first => sub {
    local %INC = (%INC, 'DBIx/QuickDB/Watcher.pm' => "$root/DBIx/QuickDB/Watcher.pm");
    local @INC = ('/nonexistent-alpha', '/nonexistent-beta');

    my @args = DBIx::QuickDB::Watcher::_watcher_inc_args($root);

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

    my @args = DBIx::QuickDB::Watcher::_watcher_inc_args($root);

    # The regression itself: '-Ilib' must never be synthesized. It may only
    # appear when the parent genuinely had 'lib' in @INC (covered below).
    ok(!(grep { $_ eq '-Ilib' } @args), "No hardcoded relative -Ilib is injected");
};

subtest relative_entries_are_absolutized => sub {
    local %INC = (%INC, 'DBIx/QuickDB/Watcher.pm' => "$root/DBIx/QuickDB/Watcher.pm");
    local @INC = ('lib', '/nonexistent-alpha');

    my @args = DBIx::QuickDB::Watcher::_watcher_inc_args($root);

    # A relative entry must be forwarded, but resolved HERE, where the cwd is
    # still the one it was meant against. Passing 'lib' through verbatim would
    # let it resolve against the watcher's cwd instead -- and since both
    # `prove -Ilib` and `use lib 'lib'` produce relative entries, an application
    # that chdir'd before starting a database would hand the watcher a different
    # Watcher.pm. That is the very skew this function exists to prevent.
    my $abs = abs_path('lib');

    ok(!(grep { $_ eq '-Ilib' } @args), "The relative entry is not forwarded verbatim");
    ok((grep { $_ eq "-I$abs" } @args), "It is forwarded resolved against the parent's cwd");

    # A path that does not resolve has nothing better to become, and is kept.
    ok((grep { $_ eq '-I/nonexistent-alpha' } @args), "An unresolvable entry is passed through as-is");
};

subtest non_string_inc_entries_are_dropped => sub {
    local %INC = (%INC, 'DBIx/QuickDB/Watcher.pm' => "$root/DBIx/QuickDB/Watcher.pm");
    local @INC = (sub { }, ['array', 'hook'], bless({}, 'Some::Hook'), '/nonexistent-alpha');

    my @args = DBIx::QuickDB::Watcher::_watcher_inc_args($root);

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

    my @args = DBIx::QuickDB::Watcher::_watcher_inc_args($root);

    is(
        scalar(grep { $_ eq "-I$root" } @args),
        1,
        "The derived root is not repeated when \@INC already contains it",
    );
};

subtest falls_back_when_no_directory_can_be_derived => sub {
    # A module loaded through an @INC hook has no real directory behind it, so
    # the load-time capture comes out undef.
    local @INC = ('/nonexistent-alpha', '/nonexistent-beta');

    my @args = DBIx::QuickDB::Watcher::_watcher_inc_args(undef);

    is(
        \@args,
        ['-I/nonexistent-alpha', '-I/nonexistent-beta'],
        "Falls back to the filtered \@INC alone rather than passing a bogus dir",
    );
};

subtest real_process_resolution => sub {
    # No argument: the real load-time capture, against this process's actual
    # state. Every arg must be a real -I of a plain string.
    my @args = DBIx::QuickDB::Watcher::_watcher_inc_args();

    # Assert the PROPERTY, never a particular directory. This ran as
    # is($args[0], "-I" . abs_path('lib')), which holds only when the module was
    # loaded from ./lib -- true under the documented `prove -Ilib`, false under
    # `make test`, where it comes from blib/lib. That made the whole
    # distribution fail its own release testing and every CPAN Testers run,
    # while looking fine in development.
    if (defined $args[0]) {
        my ($dir) = $args[0] =~ m/\A-I(.*)\z/s;

        ok(File::Spec->file_name_is_absolute($dir), "The load-time capture is an absolute path")
            or diag("got '$dir' -- a relative path would re-resolve against the watcher's cwd");

        ok(-f "$dir/DBIx/QuickDB/Watcher.pm", "It really is the directory this module was loaded from")
            or diag("'$dir' does not contain DBIx/QuickDB/Watcher.pm");
    }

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
    # skip_all, not a bare return: returning from a subtest without asserting
    # anything leaves it at "1..0", which Test2 reports as a FAILURE, so every
    # Windows smoker would have failed here.
    skip_all "Needs the Unix watcher (no POSIX signals on $^O)" if $^O eq 'MSWin32';

    my $real_lib = abs_path('lib');
    my $test_lib = abs_path('t/lib');

    # skip_all rather than skip: Test2's skip ends with "last SKIP", and with no
    # enclosing SKIP: label inside a subtest sub that throws, which the subtest
    # catches and reports as a failure.
    skip_all "Cannot locate lib/ and t/lib from this cwd"
        unless $real_lib && $test_lib && -d $real_lib && -d $test_lib;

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

    my $got = run_perl(
        cwd  => $cwd,
        env  => {QDB_DECOY_MARKER => $mark, QDB_START_TIMEOUT => 5},
        args => ["-I$real_lib", "-I$test_lib", '-e', $script, $ddir],
    );

    like($got, qr/CHILD_DONE/, "The child ran to completion");
    ok(!-e $mark, "The watcher did NOT load the decoy Watcher.pm sitting in its CWD")
        or diag("Decoy loaded -- watcher is running a different version than its parent.\nChild output:\n$got");
};

subtest chdir_after_load_does_not_reach_a_decoy => sub {
    # The harder version, and the one the absolutization above exists for: the
    # parent loads the real module through a RELATIVE @INC entry (exactly what
    # `prove -Ilib` and `use lib 'lib'` give you), and only then chdirs somewhere
    # that has its own lib/DBIx/QuickDB/Watcher.pm. Forwarding 'lib' verbatim
    # would resolve it against the new cwd and silently run the decoy.
    # skip_all, not a bare return: returning from a subtest without asserting
    # anything leaves it at "1..0", which Test2 reports as a FAILURE, so every
    # Windows smoker would have failed here.
    skip_all "Needs the Unix watcher (no POSIX signals on $^O)" if $^O eq 'MSWin32';

    my $real_lib = abs_path('lib');
    my $test_lib = abs_path('t/lib');

    # skip_all rather than skip: Test2's skip ends with "last SKIP", and with no
    # enclosing SKIP: label inside a subtest sub that throws, which the subtest
    # catches and reports as a failure.
    skip_all "Cannot locate lib/ and t/lib from this cwd"
        unless $real_lib && $test_lib && -d $real_lib && -d $test_lib;

    # A: real modules, reachable relatively. B: the decoy, chdir'd into later.
    my $a    = tempdir(CLEANUP => 1);
    my $b    = tempdir(CLEANUP => 1);
    my $mark = "$b/DECOY-WAS-LOADED";
    my $ddir = "$b/db";
    make_path("$b/lib/DBIx/QuickDB", $ddir);

    # "or skip ..., 2 and return" parsed as "or (skip(...) and return)", and the
    # return was dead code because skip never returns -- it threw instead.
    skip_all "Cannot symlink (needed to make lib/ reachable relatively)"
        unless symlink($real_lib, "$a/lib") && symlink($test_lib, "$a/tlib");

    my $src = do {
        open(my $in, '<', "$real_lib/DBIx/QuickDB/Watcher.pm") or die "Could not read Watcher.pm: $!";
        local $/;
        <$in>;
    };
    $src =~ s/^(package DBIx::QuickDB::Watcher;)/$1\nBEGIN { if (my \$f = \$ENV{QDB_DECOY_MARKER}) { open(my \$m, '>', \$f) and close(\$m) } }/m
        or die "Could not inject the decoy marker";

    open(my $out, '>', "$b/lib/DBIx/QuickDB/Watcher.pm") or die "Could not write decoy: $!";
    print $out $src;
    close($out);

    my $script = join('; ',
        'use QDB::FakeDriver',
        'use DBIx::QuickDB::Watcher',
        'chdir($ARGV[1]) or die "chdir: $!"',
        'my $db = QDB::FakeDriver->new(dir => $ARGV[0], exit_code => 0, cleanup => 0, autostart => 0)',
        'eval { $db->start; 1 }',
        'print "CHILD_DONE\n"',
    );

    # Relative -I on purpose: that is what makes %INC relative too.
    my $got = run_perl(
        cwd  => $a,
        env  => {QDB_DECOY_MARKER => $mark, QDB_START_TIMEOUT => 5},
        args => ['-Ilib', '-Itlib', '-e', $script, $ddir, $b],
    );

    like($got, qr/CHILD_DONE/, "The child ran to completion");
    ok(!-e $mark, "A chdir after load does not make the watcher pick up a decoy")
        or diag("Decoy loaded after chdir -- a relative \@INC entry was forwarded verbatim.\nChild output:\n$got");
};

done_testing;
