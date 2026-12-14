# A CGI's Content-Encoding and Content-MD5 arrive in err_headers_out.

use strict;
use warnings;

use Test::More;
use ZstdTest;

my $body = "zstd cgi body\n" x 400;
my $md5 = 'Content-MD5: Q2hlY2sgSW50ZWdyaXR5IQ==';
my %scripts;
for (['identity.cgi', "Content-Encoding: identity\\r\\n$md5"],
     ['md5.cgi', $md5],
     ['gzip.cgi', "Content-Encoding: gzip\\r\\n$md5"]) {
    $scripts{$_->[0]} = "print \"Content-Type: text/html\\r\\n$_->[1]\\r\\n\\r\\n\", \"zstd cgi body\\n\" x 400;";
}

my $s = start_httpd(
    scripts => \%scripts,
    conf => "SetOutputFilter ZSTD_COMPRESS\n",
);

my $r = $s->get('/identity.cgi', headers => ['Accept-Encoding: zstd']);
is($r->header('Content-Encoding'), 'zstd', 'CGI with Content-Encoding identity: Content-Encoding is zstd only');
ok(!defined $r->header('Content-MD5'), 'CGI with Content-Encoding identity: no Content-MD5');
is(zstd_decode($r->{body}), $body, 'CGI with Content-Encoding identity: body decodes');

$r = $s->get('/identity.cgi');
is($r->header('Content-Encoding'), 'identity', 'CGI with Content-Encoding identity, no zstd: header kept');
ok(defined $r->header('Content-MD5'), 'CGI with Content-Encoding identity, no zstd: Content-MD5 kept');

$r = $s->get('/md5.cgi', headers => ['Accept-Encoding: zstd']);
is($r->header('Content-Encoding'), 'zstd', 'CGI with Content-MD5: zstd');
ok(!defined $r->header('Content-MD5'), 'CGI with Content-MD5: dropped from the zstd response');

$r = $s->get('/gzip.cgi', headers => ['Accept-Encoding: zstd']);
is($r->header('Content-Encoding'), 'gzip', 'CGI with Content-Encoding gzip: untouched');
is($r->{body}, $body, 'CGI with Content-Encoding gzip: body untouched');
ok(defined $r->header('Content-MD5'), 'CGI with Content-Encoding gzip: Content-MD5 kept');

done_testing();
