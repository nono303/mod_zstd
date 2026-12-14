# ZstdMinLength: responses whose Content-Length is below it stay identity.

use strict;
use warnings;

use Test::More;
use ZstdTest;

my $s = start_httpd(
    files => {
        'a/999.html' => 'x' x 999, 'a/1000.html' => 'x' x 1000,
        'a/b/999.html' => 'x' x 999, 'small/999.html' => 'x' x 999,
    },
    scripts => { 'a/short.cgi' => 'print "Content-Type: text/html\r\n\r\n", "y" x 10;' },
    conf => <<'CONF',
SetOutputFilter ZSTD_COMPRESS
ZstdMinLength 1000
<Location /small/>
    ZstdMinLength 0
</Location>
CONF
);

my $r = $s->get('/a/999.html', headers => ['Accept-Encoding: zstd']);
ok(!defined $r->header('Content-Encoding') && $r->{body} eq 'x' x 999, '999 bytes: identity');
ok(($r->header('Vary') // '') !~ /Accept-Encoding/, '999 bytes: no Vary');

$r = $s->get('/a/999.html', method => 'HEAD', headers => ['Accept-Encoding: zstd']);
ok(!defined $r->header('Content-Encoding'), '999 bytes, HEAD: identity');

$r = $s->get('/a/b/999.html', headers => ['Accept-Encoding: zstd']);
ok(!defined $r->header('Content-Encoding'), '999 bytes in a subdirectory: identity');

$r = $s->get('/a/1000.html', headers => ['Accept-Encoding: zstd']);
is($r->header('Content-Encoding'), 'zstd', '1000 bytes: zstd');
is(zstd_decode($r->{body}), 'x' x 1000, '1000 bytes: decodes');

$r = $s->get('/a/short.cgi', headers => ['Accept-Encoding: zstd']);
is($r->header('Content-Encoding'), 'zstd', '10 bytes without Content-Length: zstd');

$r = $s->get('/small/999.html', headers => ['Accept-Encoding: zstd']);
is($r->header('Content-Encoding'), 'zstd', 'ZstdMinLength 0 in a Location: zstd');
$s->stop;

for my $bad ('-1', 'abc', '10k', '1.5') {
    my ($rc, $out) = config_test(conf => "ZstdMinLength '$bad'\n");
    isnt($rc, 0, "ZstdMinLength '$bad' is rejected");
    like($out, qr/ZstdMinLength must be a number of bytes, 0 or more, not '\Q$bad\E'/,
         "ZstdMinLength '$bad': message");
}
my ($rc, $out) = config_test(conf => "ZstdMinLength 10 20\n");
isnt($rc, 0, 'ZstdMinLength with two values is rejected');
($rc, $out) = config_test(conf => "<Directory /tmp>\nZstdMinLength 0\n</Directory>\n");
is($rc, 0, 'ZstdMinLength is allowed in <Directory>') or diag($out);

done_testing();
