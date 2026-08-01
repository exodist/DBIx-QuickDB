use Test2::Tools::Basic;
use Test2::Tools::Compare qw/is like/;
use Test2::Util::Table qw/table/;
use strict;
use warnings;

use IPC::Cmd qw/can_run/;
use Capture::Tiny qw/capture_stderr/;

# Nothing in the tables in this file should result in a table wider than 80
# characters, so this is an optimization.
BEGIN { $ENV{TABLE_TERM_SIZE} = 80 }

my $report_text = "\nDIAGNOSTICS INFO IN CASE OF FAILURE:\n";
my $perl_version = $];
$report_text .= join("\n", table(rows => [[ 'perl', $perl_version ]])) . "\n\n";

my $probe_stderr = capture_stderr {

{
    my %cmds = (
        SQLite => {
            sqlite3 => '--version',
        },
        PostgreSQL => {
            initdb   => '-V',
            createdb => '-V',
            postgres => '-V',
            psql     => '-V',
        },
        MySQL => {
            mysqld           => '-V',
            mysql            => '-V',
            mysql_install_db => undef,
        },
        MariaDB => {
           'mariadbd'           => '-V',
           'mariadb'            => '-V',
           'mariadb-install-db' => undef,
        },
    );

    for my $prog (sort keys %cmds) {
        my $set = $cmds{$prog};

        my @rows;
        for my $cmd (sort keys %$set) {
            my $found = can_run($cmd);

            my $ver;
            if ($found) {
                chomp($ver = $set->{$cmd} ? `$found $set->{$cmd}` : 'N/A');
                $ver =~ s/\s*$found\s*//g;
                $ver =~ s/,?\s*for.*$//g;
                $ver =~ s/\s[0-9a-f]+$//gi;
            }

            push @rows => [$cmd, $found ? 'yes' : 'no', $ver || 'N/A'];
        }

        my @table = table(
            header => ['COMMAND', 'AVAILABLE', 'VERSION'],
            rows   => \@rows,
        );

        $report_text .= join("\n", "$prog binaries:", @table) . "\n\n";
    }

}

{
    my @mods = qw{
        Capture::Tiny
        Carp
        DBD::Pg
        DBD::SQLite
        DBD::mysql
        DBD::MariaDB
        DBI
        Digest::SHA
        Fcntl
        File::Path
        File::Temp
        IPC::Cmd
        Importer
        Module::Pluggable
        POSIX
        Scalar::Util
        Test2
        Test2::API
        Test2::V0
        Time::HiRes
        parent
    };

    my @rows;
    for my $mod (sort @mods) {
        my $installed = eval "require $mod; $mod->VERSION";
        push @rows => [$mod, $installed || "N/A"];
    }

    my @table = table(
        header => ['MODULE', 'VERSION'],
        rows   => \@rows,
    );

    $report_text .= join("\n", @table) . "\n";
}
};

if (length $probe_stderr) {
    like($probe_stderr, qr/Deprecated program name\./,
        'captured provider deprecation diagnostics from version probes');
    like($probe_stderr, qr/use .*mariadb(?:d)?['"]? instead/,
        'deprecation diagnostics recommend the MariaDB command names');

    my $unexpected = $probe_stderr;
    $unexpected =~ s/^.*Deprecated program name\..*use .* instead\n//gm;
    is($unexpected, '', 'version probes emitted no other stderr');
}
else {
    pass('version probes emitted no stderr');
}

my $report = capture_stderr { print STDERR $report_text };

like($report, qr/DIAGNOSTICS INFO IN CASE OF FAILURE/, 'captured report heading');
like($report, qr/MariaDB binaries:.*mariadbd/s, 'captured MariaDB diagnostics');
like($report, qr/MySQL binaries:.*mysqld/s, 'captured MySQL diagnostics');
like($report, qr/PostgreSQL binaries:.*postgres/s, 'captured PostgreSQL diagnostics');
like($report, qr/SQLite binaries:.*sqlite3/s, 'captured SQLite diagnostics');
like($report, qr/MODULE.*Capture::Tiny/s, 'captured module diagnostics');

pass('pass');
done_testing;
