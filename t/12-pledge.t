# Content-Length is pledged to libzstd: the frame header gives the size,
# tables fit the body, and a body that does not match fails the response.

use strict;
use warnings;

use Test::More;
use File::Temp qw(tempdir);
use Time::HiRes qw(time);
use ZstdTest;

my $cgi = <<'CGI';
$| = 1;
my ($cl, $first, $second) = split(/,/, $ENV{QUERY_STRING});
print "Content-Type: text/html\r\nContent-Length: $cl\r\n\r\n";
exit 0 if $ENV{REQUEST_METHOD} eq 'HEAD';
my $line = join(' ', map { "word$_" } 1 .. 20) . "\n";
my $out = sub { my $n = shift; while ($n > 0) { my $k = $n < 65536 ? $n : 65536; print substr($line x (1 + int($k / length $line)), 0, $k); $n -= $k; } };
$out->($first);
select(undef, undef, undef, 0.3);
$out->($second);
CGI

# Headers and body in one write, so the filter sees the body before it
# has passed anything on.
my $whole = <<'CGI';
my ($cl, $n) = split(/,/, $ENV{QUERY_STRING});
print "Content-Type: text/html\r\nContent-Length: $cl\r\n\r\n" . ('x' x $n);
CGI

my $s = start_httpd(
    files => { 'm/300k.html' => gen_text(300_000, 8) },
    scripts => { 'cl.cgi' => $cgi, 'whole.cgi' => $whole },
    conf => <<'CONF',
SetOutputFilter ZSTD_COMPRESS
SetEnv ap_trust_cgilike_cl 1
KeepAliveTimeout 20
<Location /m/>
    EnableMMAP Off
</Location>
CONF
);

# curl's exit status for a response that ends early: 18 over HTTP/1.1, 92
# (stream reset) over HTTP/2.
my $cut = $s->h2c ? 92 : 18;

my $r = $s->get('/m/300k.html', headers => ['Accept-Encoding: zstd']);
is(zstd_decode($r->{body}), gen_text(300_000, 8), 'file in 8000-byte buckets decodes');
my ($frame) = zstd_frames($r->{body});
is($frame->{content_size}, 300_000, 'file in 8000-byte buckets: frame header gives its size');

$r = $s->get('/cl.cgi?50000,25000,25000', headers => ['Accept-Encoding: zstd']);
is(length(zstd_decode($r->{body}) // ''), 50_000, 'CGI with a matching Content-Length decodes');
($frame) = zstd_frames($r->{body});
is($frame->{content_size}, 50_000, 'CGI with a matching Content-Length: frame header gives its size');

my %bad = (
    '100000,25000,25000' => ['shorter', 'shorter body'],
    '1000,500,4500' => ['longer', 'longer body'],
    '4000000,1500000,1500000' => ['shorter', 'shorter body across several worker jobs'],
);
for my $q (sort keys %bad) {
    my ($word, $name) = @{$bad{$q}};
    my $t = time;
    $r = $s->get("/cl.cgi?$q", headers => ['Accept-Encoding: zstd']);
    my $took = time - $t;
    is($r->{curl}, $cut, "$name: the client sees the response end early") or diag($r->{err});
    ok($took < 10, "$name: without waiting for the keep-alive timeout (took ${took}s)");
    my ($cl) = split(/,/, $q);
    like($s->error_log, qr/AH30317: Response body is $word than its Content-Length of $cl/,
         "$name: error log");
}

# Too long before the headers have gone out: a complete 502 page.
$r = $s->get('/whole.cgi?1000,5000', headers => ['Accept-Encoding: zstd']);
is($r->{code} . ' ' . $r->{curl}, '502 0', 'longer body before any output: a complete 502')
    or diag($r->{err});
like($r->{body}, qr/Bad Gateway/, 'longer body before any output: the error page');
ok(!defined $r->header('Content-Encoding'), 'longer body before any output: no Content-Encoding');
like($s->error_log, qr/AH30317: Response body is longer than its Content-Length of 1000/,
     'longer body before any output: error log');

$r = $s->get('/cl.cgi?5000,2500,2500', method => 'HEAD', headers => ['Accept-Encoding: zstd']);
is($r->{code}, 200, 'HEAD with Content-Length and no body: 200');
is($r->header('Content-Encoding'), 'zstd', 'HEAD with Content-Length and no body: zstd');
unlike($s->error_log, qr/Content-Length of 5000/, 'HEAD with Content-Length and no body: no error');
$s->stop;

# A failed response must not land in mod_cache.
$s = start_httpd(
    modules => ['cache', 'cache_disk'],
    scripts => { 'c/cl.cgi' => $cgi =~ s/\\r\\n\\r\\n";/\\r\\nCache-Control: max-age=600\\r\\n\\r\\n";/r },
    conf => <<'CONF',
SetOutputFilter ZSTD_COMPRESS
SetEnv ap_trust_cgilike_cl 1
CacheRoot __ROOT__/logs
CacheEnable disk /c/
CacheHeader on
CONF
);
for my $try (1, 2) {
    $r = $s->get('/c/cl.cgi?100000,25000,25000', headers => ['Accept-Encoding: zstd']);
    is($r->{curl}, $cut, "shorter body behind mod_cache, request $try: the response ends early")
        or diag($r->{err});
    unlike($r->header('X-Cache') // '', qr/HIT/, "shorter body behind mod_cache, request $try: not served from the cache");
}
$s->stop;

# A pledge that libzstd refuses leaves the response as it is.
SKIP: {
    skip 'no C compiler for the libzstd stand-in', 7 unless system('cc --version >/dev/null 2>&1') == 0;
    my $dir = tempdir('shim-XXXXXXXX', DIR => $ENV{ZT_TMP} || File::Spec->tmpdir, CLEANUP => 1);
    write_file("$dir/shim.c", "#include <stddef.h>\n"
               . "size_t ZSTD_CCtx_setPledgedSrcSize(void *c, unsigned long long n)\n"
               . "{ (void)c; (void)n; return (size_t)-1; }\n");
    system("cc -shared -fPIC -o $dir/shim.so $dir/shim.c") == 0 or die "shim build failed";
    my $page = gen_text(300_000, 10);
    $s = start_httpd(
        modules => ['proxy', 'proxy_http'],
        env => { LD_PRELOAD => "$dir/shim.so" },
        files => { 'f.html' => $page, 'b/f.html' => $page },
        scripts => { 'cl.cgi' => $cgi },
        conf => <<'CONF',
SetOutputFilter ZSTD_COMPRESS
SetEnv ap_trust_cgilike_cl 1
<Location /b/>
    SetEnv no-zstd 1
</Location>
ProxyPass /p/ http://127.0.0.1:__PORT__/b/
CONF
    );
    my $cgi_body = join(' ', map { "word$_" } 1 .. 20) . "\n";
    $cgi_body = substr($cgi_body x (1 + int(25_000 / length $cgi_body)), 0, 25_000) x 2;
    for my $c (['/f.html', $page, 'default handler'], ['/cl.cgi?50000,25000,25000', $cgi_body, 'CGI'],
               ['/p/f.html', $page, 'mod_proxy_http']) {
        my ($path, $body, $name) = @$c;
        $r = $s->get($path, headers => ['Accept-Encoding: zstd'], timeout => 10);
        is($r->{code} . ' ' . $r->{curl} . ' ' . ($r->header('Content-Encoding') // 'identity'),
           '200 0 identity', "pledge refused, $name: 200, uncompressed") or diag($r->{err});
        ok($r->{body} eq $body, "pledge refused, $name: the whole body");
    }
    like($s->error_log, qr/AH30315: \[CREATE_CTX\] ZSTD_CCtx_setPledgedSrcSize\(300000\)/,
         'pledge refused: the error log says why');
    $s->stop;
}

# Level 19 for a 40 KB body: the tables fit the body, not the level.
$s = start_httpd(
    one_child => 1,
    files => { 'm/40k.html' => gen_text(40_000, 9) },
    conf => "SetOutputFilter ZSTD_COMPRESS\nZstdCompressionLevel 19\nEnableMMAP Off\n",
);
my @kids = $s->children;
die "expected one MPM child, found @kids\n" unless @kids == 1;
my ($before) = ZstdTest::read_file("/proc/$kids[0]/status") =~ /^VmHWM:\s+(\d+) kB/m;
$r = $s->get('/m/40k.html', headers => ['Accept-Encoding: zstd']);
is(zstd_decode($r->{body}), gen_text(40_000, 9), 'level 19, 40 KB in 8000-byte buckets decodes');
my ($after) = ZstdTest::read_file("/proc/$kids[0]/status") =~ /^VmHWM:\s+(\d+) kB/m;
my $grew = ($after - $before) >> 10;
ok($grew < 20, "level 19, 40 KB: peak memory grew by less than 20 MiB (grew $grew MiB)");

done_testing();
