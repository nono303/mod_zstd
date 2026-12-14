# Responses the filter leaves alone.

use strict;
use warnings;

use Test::More;
use ZstdTest;

my $text = gen_text(20_000);

my $s = start_httpd(
    modules => ['include'],
    files => {
        'f.html'    => $text,
        'skip.html' => $text,
        'f.txt.gz'  => "not really gzip\n" . $text,
        'id/f.html' => $text,
        'ssi.shtml' => "before\n<!--#include virtual=\"/inc.html\" -->\nafter\n",
        'inc.html'  => "included " . gen_text(5000, 7),
    },
    scripts => {
        'nocontent.cgi' => 'print "Status: 204 No Content\r\n\r\n";',
        'partial.cgi' => 'print "Status: 206 Partial Content\r\nContent-Type: text/html\r\n'
                       . 'Content-Range: bytes 0-9/100\r\n\r\n0123456789";',
        'gzip.cgi' => 'print "Content-Type: text/html\r\nContent-Encoding: gzip\r\n\r\n", "x" x 5000;',
    },
    conf => <<'CONF',
SetOutputFilter ZSTD_COMPRESS
AddEncoding gzip .gz
SetEnvIf Request_URI skip\.html$ no-zstd
AddType text/html .shtml
AddOutputFilter INCLUDES .shtml
<Directory "__ROOT__/htdocs">
    Options +Includes
</Directory>
<Location /id/>
    Header set Content-Encoding identity early
    Header set Content-MD5 Q2hlY2sgSW50ZWdyaXR5IQ== early
</Location>
CONF
);

my $r = $s->get('/skip.html', headers => ['Accept-Encoding: zstd']);
ok(!defined $r->header('Content-Encoding') && $r->{body} eq $text, 'no-zstd: identity');
ok(($r->header('Vary') // '') !~ /Accept-Encoding/, 'no-zstd: no Vary');

$r = $s->get('/f.txt.gz', headers => ['Accept-Encoding: zstd']);
is($r->header('Content-Encoding'), 'gzip', 'already encoded: Content-Encoding stays gzip');
is($r->{body}, "not really gzip\n" . $text, 'already encoded: body untouched');

$r = $s->get('/gzip.cgi', headers => ['Accept-Encoding: zstd']);
is($r->header('Content-Encoding'), 'gzip', 'CGI with Content-Encoding gzip: untouched');
is($r->{body}, 'x' x 5000, 'CGI with Content-Encoding gzip: body untouched');

$r = $s->get('/id/f.html', headers => ['Accept-Encoding: zstd']);
is($r->header('Content-Encoding'), 'zstd', 'Content-Encoding identity is replaced by zstd');
ok(!defined $r->header('Content-MD5'), 'Content-MD5 removed from a zstd response');
is(zstd_decode($r->{body}), $text, 'identity body decodes');

$r = $s->get('/nocontent.cgi', headers => ['Accept-Encoding: zstd']);
is($r->{code}, 204, '204: status');
ok(!defined $r->header('Content-Encoding'), '204: no Content-Encoding');

$r = $s->get('/partial.cgi', headers => ['Accept-Encoding: zstd']);
is($r->{code}, 206, 'Content-Range: status 206');
ok(!defined $r->header('Content-Encoding'), 'Content-Range: no Content-Encoding');
is($r->{body}, '0123456789', 'Content-Range: body untouched');

$r = $s->get('/ssi.shtml', headers => ['Accept-Encoding: zstd']);
is($r->header('Content-Encoding'), 'zstd', 'SSI page: zstd');
is(zstd_decode($r->{body}), "before\nincluded " . gen_text(5000, 7) . "\nafter\n",
   'SSI page: subrequest output is compressed once, with the page');

$r = $s->get('/f.html', headers => ['Accept-Encoding: zstd']);
is(zstd_decode($r->{body}), $text, 'filter still works after the skips');

done_testing();
