use strict;
use warnings;

use Test2::V0;
use File::Find qw/find/;

# File::Temp derives its candidate names from rand(). Forked processes inherit
# the parent's rand state, and processes seeded identically (Test2::Plugin::SRand's
# shared date seed, or a suite that calls srand($fixed) for reproducible fixtures)
# walk byte-identical name sequences. mkdir is exclusive, so two LIVE instances
# never share a directory -- the hazard is name RECYCLING. Every process tries the
# freed name first, and database instances are created and destroyed continuously,
# so a delete/create race between unrelated processes becomes routine rather than
# astronomically unlikely. Two processes then copy into one path and corrupt the
# database.
#
# Embedding $$ makes the name space per-process and closes that race. This has
# been fixed twice: once for DB-QUICK-*/DB-QUICK-CLONE-*, and again for the Pool
# instance dir, which was missed the first time and shipped the bug for another
# eight releases. This test is the guard against a third occurrence.
#
# Static scan by design: it needs no database server, so it runs everywhere and
# catches a new call site the moment it is added rather than when some CI job
# happens to lose the race.

my $libdir = -d 'lib' ? 'lib' : '../lib';

plan skip_all => "Cannot locate lib/ directory to scan"
    unless -d $libdir;

my @files;
find(
    {
        no_chdir => 1,
        wanted   => sub { push @files => $File::Find::name if -f $_ && m/\.pm$/ },
    },
    $libdir,
);

@files = sort @files;

plan skip_all => "No modules found under '$libdir' to scan" unless @files;

my $found_any = 0;

for my $file (@files) {
    open(my $fh, '<', $file) or die "Could not open '$file': $!";
    my @lines = <$fh>;
    close($fh);

    my $in_pod = 0;

    for my $idx (0 .. $#lines) {
        my $line = $lines[$idx];
        my $no   = $idx + 1;

        # Only real calls. Documentation is skipped explicitly rather than
        # incidentally: a POD example such as C<tempdir("foo-XXXX")> is prose,
        # not a call site, and would otherwise fail the assertion below.
        if ($line =~ m/^=cut\b/) { $in_pod = 0; next }
        if ($line =~ m/^=\w+/)   { $in_pod = 1; next }
        next if $in_pod;

        next unless $line =~ m/\b(tempdir|tempfile)\s*\(/;
        next if $line =~ m/^\s*#/;

        # The template is the first argument, and only a literal one can be
        # checked statically. A template built from a variable is out of scope.
        my (undef, $template) = $line =~ m/\b(?:tempdir|tempfile)\s*\(\s*(["'])(.*?)\1/;

        next unless defined $template;

        # A template with no X placeholders is not a generated name at all.
        next unless $template =~ m/X/;

        $found_any++;

        like(
            $template,
            qr/\$\$/,
            "$file line $no: template '$template' includes the pid",
        );
    }
}

ok($found_any, "Scan actually found literal tempdir/tempfile templates to check")
    or diag("The scan matched nothing -- the regex has probably drifted from the code");

done_testing;
