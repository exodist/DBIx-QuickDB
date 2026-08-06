use strict;
use warnings;

use Test2::V0;
use File::Find qw/find/;

# Every tempdir/tempfile template in lib/ must contain $$. File::Temp draws
# names from rand(), so identically-seeded processes walk the same sequence and
# recycle freed names, and two of them copying into one dir corrupts a database.
# That has now been fixed twice, so this is the guard against a third.
#
# A static scan, so it needs no database server and catches a new call site when
# it is added rather than when some CI job loses the race.

# By contents, not by name: a bare -d 'lib' also matches t/lib from cwd t/.
my ($libdir) = grep { -f "$_/DBIx/QuickDB.pm" } qw{lib ../lib};

plan skip_all => "Cannot locate the distribution's lib/ directory to scan"
    unless $libdir;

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
    my $content = do {
        open(my $fh, '<', $file) or die "Could not open '$file': $!";
        local $/;
        <$fh>;
    };

    # Blank out POD so a documentation example is not read as a call
    # site. Newlines are preserved to keep line numbers accurate.
    $content =~ s{^(=\w+.*?)(^=cut[^\n]*$|\z)}{"\n" x (($1 . $2) =~ tr/\n//)}gmse;

    while ($content =~ m/\b(tempdir|tempfile)\s*\(/g) {
        my $fn     = $1;
        my $pos    = pos($content);
        my $before = substr($content, 0, $pos);
        my $no     = 1 + ($before =~ tr/\n//);
        my $rest   = substr($content, $pos);

        # Skip mentions inside a comment: this distribution's prose does
        # name these calls, and an unverifiable site fails hard below.
        my $line_start = rindex($before, "\n") + 1;
        next if substr($before, $line_start) =~ m/#/;

        # First argument. Matched from the open paren so a call split
        # across lines is still checked.
        my (undef, $template) = $rest =~ m/\A\s*(["'])(.*?)\1/;

        # Fail rather than skip: a variable template, or a bare tempdir()
        # taking File::Temp's pid-free default, is what this test hunts.
        unless (defined $template) {
            fail("$file line $no: $fn() has no literal template, so the pid cannot be verified statically");
            diag("Give it a literal template containing \$\$, or check this site by hand and teach this test about it.");
            next;
        }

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

# Exact count, so a whole file cannot drop out of coverage unnoticed.
is($found_any, 4, "Scan reached every known tempdir/tempfile template in lib/")
    or diag("Expected 4 checked templates. If a call site was legitimately added or removed, update this count; if not, the scan has gone blind.");

done_testing;
