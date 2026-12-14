# Accept-Encoding per RFC 9110 section 12.5.3: q values, parameters and
# malformed elements.

use strict;
use warnings;

use Test::More;
use ZstdTest;

my $text = gen_text(20_000);

my $s = start_httpd(
    files => { 'f.html' => $text },
    conf  => "SetOutputFilter ZSTD_COMPRESS\n",
);

my %ident = (
    'zstd;Q=0'          => 'upper-case Q',
    'zstd;q=0.0000'     => 'four decimals',
    'zstd;q=0.5;q=0'    => 'two q parameters',
    'zstd;level=1;q=0'  => 'q after another parameter',
    'zstd;q=abc'        => 'q not a number',
    'zstd;q=1.5'        => 'q above 1',
    'zstd;q="0.5"'      => 'quoted q',
    'zstd;q='           => 'empty q',
    'zstd;q'            => 'q without a value',
    'zstd;=1'           => 'parameter without a name',
    'zstd; q = 1'       => 'spaces around =',
    'zstd x'            => 'junk after the coding',
    'zstd;q=1 x'        => 'junk after the q value',
);
for my $ae (sort keys %ident) {
    my $r = $s->get('/f.html', headers => ["Accept-Encoding: $ae"]);
    ok(!defined $r->header('Content-Encoding') && $r->{body} eq $text,
       "identity for '$ae' ($ident{$ae})");
}

done_testing();
