package QDB::FakeDriver;
use strict;
use warnings;

use parent 'DBIx::QuickDB::Driver';

use DBIx::QuickDB::Util::HashBase qw{
    <exit_code
    <run_seconds
    <start_script
    <shell_script
};

# A driver with no database behind it, used to drive the REAL watcher and the
# REAL Driver::start against a server whose behavior the test dictates.
#
# The point is coverage of the wiring rather than of any database: the unit
# tests around _reap_server prove the helper works, but only an actual watch
# loop proves the loop calls it, records the status where start() looks, and
# that start() acts on it. Removing the _reap_server call from the loop used to
# leave the whole suite passing.
#
# The "server" is a bare perl process, so this needs no database binaries and
# runs everywhere the watcher itself does.

sub viable { (1, undef) }

sub socket {
    my $self = shift;
    # Deliberately never created: start() polls for this, so a server that
    # exits is the only thing that can end the wait.
    return $self->{+DIR} . "/fake.sock";
}

sub start_command {
    my $self = shift;

    # A /bin/sh server rather than a perl one. That matters for exactly one
    # test: perl resets SIGCHLD to its default at interpreter startup, so a perl
    # server can never report the disposition the watcher handed it, while sh
    # passes it straight through.
    return ('/bin/sh', '-c', $self->{+SHELL_SCRIPT}) if defined $self->{+SHELL_SCRIPT};

    return ($^X, '-e', $self->{+START_SCRIPT}) if defined $self->{+START_SCRIPT};

    my $code    = $self->{+EXIT_CODE}   // 0;
    my $seconds = $self->{+RUN_SECONDS} // 0;

    return ($^X, '-e', "sleep $seconds; exit $code");
}

sub bootstrap     { }
sub write_config  { }
sub load_sql      { }
sub connect_string { 'dbi:FakeDriver:' }
sub shell_command { ($^X, '-e', 'exit 0') }

1;
