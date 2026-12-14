# zstd yields to br or gzip when the client gives them a higher q.

use strict;
use warnings;

use Test::More;
use ZstdTest;

my $text = gen_text(20_000);

my $s = start_httpd(
    modules => ['deflate', 'brotli'],
    files => { 'f.html' => $text, 'gz/f.html' => $text, 'br/f.html' => $text },
    conf  => <<'CONF',
SetOutputFilter ZSTD_COMPRESS
<Location /gz/>
    SetOutputFilter ZSTD_COMPRESS;DEFLATE
</Location>
<Location /br/>
    SetOutputFilter ZSTD_COMPRESS;BROTLI_COMPRESS
</Location>
CONF
);

my %ident = (
    'zstd;q=0.5, gzip;q=0.9' => 'gzip higher',
    'x-gzip;q=0.9, zstd;q=0.5' => 'x-gzip higher',
    'br;q=1, zstd;q=0.5' => 'br higher',
    'zstd;q=0.999, br' => 'br without q is 1',
    'gzip;q=1, gzip;q=0, zstd;q=0.5' => 'first gzip element wins',
    'GZIP;q=0.6, zstd;q=0.5' => 'coding names ignore case',
);
for my $ae (sort keys %ident) {
    my $r = $s->get('/f.html', headers => ["Accept-Encoding: $ae"]);
    ok(!defined $r->header('Content-Encoding') && $r->{body} eq $text,
       "no zstd for '$ae' ($ident{$ae})");
}

my $r = $s->get('/gz/f.html', headers => ['Accept-Encoding: zstd;q=0.5, gzip;q=0.9']);
is($r->header('Content-Encoding'), 'gzip', 'mod_deflate answers gzip;q=0.9 over zstd;q=0.5');

$r = $s->get('/br/f.html', headers => ['Accept-Encoding: br;q=1, zstd;q=0.5']);
is($r->header('Content-Encoding'), 'br', 'mod_brotli answers br;q=1 over zstd;q=0.5');

done_testing();
