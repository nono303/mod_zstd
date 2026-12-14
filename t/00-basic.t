# Which requests get zstd, and what a zstd response looks like.

use strict;
use warnings;

use Test::More;
use ZstdTest;

my $text = gen_text(100_000);

my $s = start_httpd(
    files => { 'index.html' => $text, 'empty.txt' => '' },
    conf  => "AddOutputFilterByType ZSTD_COMPRESS text/html text/plain\n",
);

my $r = $s->get('/index.html', headers => ['Accept-Encoding: zstd']);
is($r->{code}, 200, 'zstd: status 200');
is($r->header('Content-Encoding'), 'zstd', 'zstd: Content-Encoding');
like($r->header('Vary') // '', qr/Accept-Encoding/, 'zstd: Vary');
my $cl = $r->header('Content-Length');
ok(!defined $cl || $cl == length($r->{body}), 'zstd: Content-Length, if any, is the zstd length');
my $d = zstd_decode($r->{body});
ok(defined $d && $d eq $text, 'zstd: body decodes to the file');
ok(length($r->{body}) < length($text) / 2, 'zstd: body is compressed');

$r = $s->get('/index.html');
is($r->{code}, 200, 'no Accept-Encoding: status 200');
ok(!defined $r->header('Content-Encoding'), 'no Accept-Encoding: identity');
like($r->header('Vary') // '', qr/Accept-Encoding/, 'no Accept-Encoding: Vary');
is($r->header('Content-Length'), length($text), 'no Accept-Encoding: Content-Length');
ok($r->{body} eq $text, 'no Accept-Encoding: body is the file');

my %ident = (
    'gzip, deflate, br' => 'other codings only',
    'zstd;q=0' => 'q=0',
    'zstd;q=0.0' => 'q=0.0',
    'zstd;q=0.000' => 'q=0.000',
    'zstd ;q=0' => 'OWS before ;',
    'zstd; q=0' => 'OWS after ;',
    'zstd;;q=0' => 'empty parameter',
    'zstdx' => 'longer token',
    'x-zstd' => 'x-zstd',
    '*' => 'wildcard',
    'zstd;q=0, zstd' => 'first zstd wins (q=0)',
    'identity' => 'identity',
);
for my $ae (sort keys %ident) {
    $r = $s->get('/index.html', headers => ["Accept-Encoding: $ae"]);
    ok(!defined $r->header('Content-Encoding') && $r->{body} eq $text,
       "identity for '$ae' ($ident{$ae})");
    like($r->header('Vary') // '', qr/Accept-Encoding/, "Vary for '$ae'");
}

my %zstd = (
    'gzip, zstd' => 'second element',
    'ZSTD' => 'upper case',
    "gzip,\tzstd" => 'tab before zstd',
    'gzip , zstd' => 'OWS around the comma',
    'zstd;q=1' => 'q=1',
    'zstd;q=0.001' => 'q=0.001',
    'x-zstd, zstd' => 'x-zstd before zstd',
    'zstd, zstd;q=0' => 'first zstd wins (q=1)',
    'gzip;q=1;foo="a,b", zstd' => 'quoted comma in a parameter',
    'br, zstd' => 'br listed first, same q',
    'gzip;q=0.5, zstd' => 'gzip with a lower q',
    'zstd;q=0.5, gzip;q=0.5, br;q=0.5' => 'equal q for all',
    'br;q=0, gzip;q=0, zstd;q=0.1' => 'br and gzip refused',
);
for my $ae (sort keys %zstd) {
    $r = $s->get('/index.html', headers => ["Accept-Encoding: $ae"]);
    is($r->header('Content-Encoding'), 'zstd', "zstd for '$ae' ($zstd{$ae})");
    $d = zstd_decode($r->{body});
    ok(defined $d && $d eq $text, "body decodes for '$ae'");
}

$r = $s->get('/index.html', headers => ['Accept-Encoding: gzip', 'Accept-Encoding: zstd']);
is($r->header('Content-Encoding'), 'zstd', 'zstd in a second Accept-Encoding line');

$r = $s->get('/empty.txt', headers => ['Accept-Encoding: zstd']);
is($r->header('Content-Encoding'), 'zstd', 'empty body: zstd');
$d = zstd_decode($r->{body});
ok(defined $d && $d eq '', 'empty body: decodes to nothing');

$r = $s->get('/index.html', method => 'HEAD', headers => ['Accept-Encoding: zstd']);
is($r->{code}, 200, 'HEAD: status 200');
is($r->header('Content-Encoding'), 'zstd', 'HEAD: Content-Encoding');
$r = $s->stream_get('/index.html', method => 'HEAD', headers => ['Accept-Encoding: zstd']);
is($r->{code} . ' ' . length($r->{raw}), '200 0', 'HEAD: no body on the wire');

done_testing();
