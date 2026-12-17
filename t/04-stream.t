# Streaming: output reaches the client while the handler is still running,
# and bodies written in many pieces decode in full.

use strict;
use warnings;

use Test::More;
use ZstdTest;

my $big = gen_text(3_000_000, 3);

my $s = start_httpd(
    files => { 'big.html' => $big },
    scripts => {
        'slow.cgi' => <<'CGI',
$| = 1;
print "Content-Type: text/html\r\n\r\n";
print "part1\n";
sleep 2;
print "part2\n";
CGI
        'pieces.cgi' => <<'CGI',
$| = 1;
print "Content-Type: text/html\r\n\r\n";
print "line $_ " . ("x" x ($_ % 97)) . "\n" for 1 .. 3000;
CGI
        'late.cgi' => <<'CGI',
$| = 1;
print "Content-Type: text/html\r\n\r\n";
sleep 1;
print "late body\n";
CGI
    },
    conf => "SetOutputFilter ZSTD_COMPRESS\n",
);

my $r = $s->stream_get('/slow.cgi', headers => ['Accept-Encoding: zstd']);
is($r->header('Content-Encoding'), 'zstd', 'slow CGI: zstd');
ok($r->{complete}, 'slow CGI: response complete');
is(zstd_decode($r->{body}), "part1\npart2\n", 'slow CGI: body decodes');
$r = $s->stream_get('/slow.cgi');
ok(!defined $r->header('Content-Encoding'), 'slow CGI without zstd: identity');
is($r->body_at(1.5), "part1\n",
   'slow CGI without zstd: the first part reaches the client before the CGI writes the second');

my $expect = join('', map { "line $_ " . ("x" x ($_ % 97)) . "\n" } 1 .. 3000);
$r = $s->get('/pieces.cgi', headers => ['Accept-Encoding: zstd']);
is(zstd_decode($r->{body}), $expect, 'CGI body written in 3000 pieces decodes');

$r = $s->stream_get('/late.cgi', headers => ['Accept-Encoding: zstd']);
ok($r->{complete}, 'CGI that pauses before its body: response complete');
is(zstd_decode($r->{body}), "late body\n", 'CGI that pauses before its body: body decodes');

$r = $s->get('/big.html', headers => ['Accept-Encoding: zstd']);
is(zstd_decode($r->{body}), $big, '3 MB file decodes');
$s->stop;

# nono303/mod_zstd#13: a CGI whose output is not ready when the filter reads
# it, through the README's mod_filter chain with mod_deflate, over h2c.
my $page = gen_text(65_000, 13);
my $writer = <<'CGI';
$| = 1;
open(my $fh, '<', "$ENV{DOCUMENT_ROOT}/page.txt") or die;
local $/;
my $page = <$fh>;
my $n = $ENV{QUERY_STRING} eq 'late' ? 0 : int(length($page) / 2);
print "Content-Type: text/html\r\n\r\n", substr($page, 0, $n);
select(undef, undef, undef, 0.3);
print substr($page, $n);
CGI
$s = start_httpd(
    h2c => 1,
    mpm => h2c_mpm(),
    modules => ['deflate'],
    files => { 'page.txt' => $page },
    scripts => { 'page.cgi' => $writer },
    conf => <<'CONF',
FilterDeclare COMPRESS_ZSTD CONTENT_SET
FilterProvider COMPRESS_ZSTD ZSTD_COMPRESS "%{Content_Type}=~ /.*/"
FilterProtocol COMPRESS_ZSTD ZSTD_COMPRESS change=yes;byteranges=no
FilterDeclare COMPRESS_DEFLATE CONTENT_SET
FilterProvider COMPRESS_DEFLATE DEFLATE "%{Content_Type} =~ m#^text/html#"
FilterProtocol COMPRESS_DEFLATE DEFLATE change=yes;byteranges=no
FilterChain COMPRESS_ZSTD COMPRESS_DEFLATE
ZstdCompressionLevel 8
CONF
);
for my $q ('late', 'mid') {
    $r = $s->get("/page.cgi?$q", headers => ['Accept-Encoding: gzip, deflate, br, zstd']);
    is($r->{curl}, 0, "h2c, CGI that pauses ($q): the stream ends cleanly") or diag($r->{err});
    is($r->header('Content-Encoding'), 'zstd', "h2c, CGI that pauses ($q): zstd");
    is(zstd_decode($r->{body}), $page, "h2c, CGI that pauses ($q): body decodes");
}

done_testing();
