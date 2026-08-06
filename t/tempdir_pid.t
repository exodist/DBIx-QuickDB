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

# Identify the tree by its contents, not by the name 'lib'. A bare -d 'lib' test
# also matches t/lib when the cwd is t/, and the scan then quietly targeted the
# wrong directory, found nothing, and failed the exact-count guard below instead
# of skipping as this file intends.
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

    # Blank out POD before scanning, so a documentation example such as
    # C<tempdir("foo-XXXX")> is not mistaken for a call site. Newlines are
    # preserved so the line numbers reported below stay accurate.
    $content =~ s{^(=\w+.*?)(^=cut[^\n]*$|\z)}{"\n" x (($1 . $2) =~ tr/\n//)}gmse;

    while ($content =~ m/\b(tempdir|tempfile)\s*\(/g) {
        my $fn     = $1;
        my $pos    = pos($content);
        my $before = substr($content, 0, $pos);
        my $no     = 1 + ($before =~ tr/\n//);
        my $rest   = substr($content, $pos);

        # Skip mentions inside a comment. This matters more than it looks:
        # failing to verify a template is a hard failure below, so without this
        # any prose in lib/ that happens to write tempdir() -- and this
        # distribution's comments do discuss these calls by name -- would turn
        # the suite red for text that is not a call site at all.
        #
        # Judged by "is there a # earlier on this line", which also covers
        # trailing comments. A '#' inside a string earlier on the same line
        # would make us skip a real call, which is merely the old behavior and
        # far better than crying wolf.
        my $line_start = rindex($before, "\n") + 1;
        next if substr($before, $line_start) =~ m/#/;

        # The template is the first argument. Matching from the open paren
        # rather than within a single line means a call broken across lines --
        # which is how these read once they take more than a couple of options
        # -- is still checked. Getting that wrong is not hypothetical: this
        # file's own Util.pm call site went unscanned for exactly that reason.
        my (undef, $template) = $rest =~ m/\A\s*(["'])(.*?)\1/;

        # No literal first argument. Do not skip quietly: a template built from
        # a variable, or a bare tempdir() taking File::Temp's pid-free default
        # of 'XXXXXXXXXX', is precisely the kind of site this test exists to
        # catch, and a silent skip would read as "checked and fine".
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

# Guards against the scan silently going blind -- a regex drift, or POD/heredoc
# handling that swallows a whole file. Every call site currently in lib/ must be
# reached, so this is an exact count, not a "did we find anything".
is($found_any, 4, "Scan reached every known tempdir/tempfile template in lib/")
    or diag("Expected 4 checked templates. If a call site was legitimately added or removed, update this count; if not, the scan has gone blind.");

done_testing;
