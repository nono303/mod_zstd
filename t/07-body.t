# The body loop: output streams while the handler works, blocks are as
# large as libzstd makes them, and memory does not grow with the body. HEAD,
# Range, a context that cannot be made, and buckets after the EOS.

use strict;
use warnings;

use Test::More;
use File::Basename qw(dirname);
use File::Temp qw(tempdir);
use ZstdTest;

my $s = start_httpd(
    files => { 'm/1m.html' => gen_text(1_048_576, 5), 'one.html' => gen_text(50_000, 6) },
    scripts => {
        'slow.cgi' => <<'CGI',
$| = 1;
print "Content-Type: text/html\r\n\r\n";
print "part1\n";
sleep 2;
print "part2\n";
CGI
        'late.cgi' => <<'CGI',
$| = 1;
print "Content-Type: text/html\r\n\r\n";
sleep 2;
print "late body\n";
CGI
    },
    conf => <<'CONF',
SetOutputFilter ZSTD_COMPRESS
<Location /m/>
    EnableMMAP Off
</Location>
CONF
);

my $r = $s->stream_get('/slow.cgi', headers => ['Accept-Encoding: zstd']);
is($r->header('Content-Encoding'), 'zstd', 'slow CGI: zstd');
is(zstd_decode_partial($r->body_at(1.5)), "part1\n",
   'slow CGI: the first part reaches the client before the CGI writes the second');
is(zstd_decode($r->{body}), "part1\npart2\n", 'slow CGI: whole body decodes');

$r = $s->stream_get('/late.cgi', headers => ['Accept-Encoding: zstd']);
ok(defined $r->{t_headers} && $r->{t_headers} < 1.5,
   'CGI that pauses before its body: headers arrive during the pause')
    or diag("headers after " . ($r->{t_headers} // 'never'));
is(zstd_decode($r->{body}), "late body\n", 'CGI that pauses before its body: body decodes');

# Without mmap the file arrives in 8000-byte buckets. Each must not end a
# block: a 1 MiB body fits in nine 128 KiB blocks.
$r = $s->get('/m/1m.html', headers => ['Accept-Encoding: zstd']);
is(zstd_decode($r->{body}), gen_text(1_048_576, 5), '1 MiB in small buckets decodes');
my ($frame) = zstd_frames($r->{body});
my $blocks = scalar @{$frame->{blocks}};
ok($blocks <= 9, "1 MiB in small buckets: at most 9 blocks (got $blocks)");

# A body that arrives in one bucket is compressed as a whole, so the frame
# header gives its size.
$r = $s->get('/one.html', headers => ['Accept-Encoding: zstd']);
is(zstd_decode($r->{body}), gen_text(50_000, 6), 'body in one bucket decodes');
($frame) = zstd_frames($r->{body});
is($frame->{content_size}, 50_000, 'body in one bucket: frame header gives its size');

# A compressed response serves no ranges.
$r = $s->get('/one.html', headers => ['Accept-Encoding: zstd', 'Range: bytes=0-99']);
is($r->{code} . ' ' . ($r->header('Content-Range') // 'none'), '200 none',
   'Range on a zstd response: 200 and no Content-Range');
is(zstd_decode($r->{body}), gen_text(50_000, 6), 'Range on a zstd response: the whole body decodes');
ok(!defined $r->header('Accept-Ranges'), 'a zstd response has no Accept-Ranges')
    or diag($r->header('Accept-Ranges'));
$r = $s->get('/one.html', headers => ['Accept-Encoding: zstd', 'Request-Range: bytes=0-99']);
is($r->{code} . ' ' . ($r->header('Content-Range') // 'none') . ' ' . length(zstd_decode($r->{body}) // ''),
   '200 none 50000', 'Request-Range on a zstd response: 200, no Content-Range and the whole body');
$r = $s->get('/one.html', headers => ['Range: bytes=0-99']);
is($r->{code} . ' ' . length($r->{body}), '206 100', 'Range on an identity response: 206');
$s->stop;

# HEAD gets the Content-Encoding, Vary and ETag of GET, and either GET's
# Content-Length or none, whatever the handler sends for it.
my $page = gen_text(50_000, 7);
my $big = gen_text(1_048_576, 8);
my $cl = <<'CGI';
print "Content-Type: text/html\r\nContent-Length: 50000\r\n\r\n";
exit 0 if $ENV{REQUEST_METHOD} eq 'HEAD';
print "x" x 50000;
CGI
my $h = start_httpd(
    modules => ['proxy', 'proxy_http'],
    files => { 'one.html' => $page, 'm/one.html' => $page, 'big.html' => $big,
               'b/one.html' => $page, 'b/big.html' => $big },
    scripts => { 'cl.cgi' => $cl },
    conf => <<'CONF',
SetOutputFilter ZSTD_COMPRESS
SetEnv ap_trust_cgilike_cl 1
<Location /m/>
    EnableMMAP Off
</Location>
<Location /b/>
    SetEnv no-zstd 1
</Location>
ProxyPass /p/ http://127.0.0.1:__PORT__/b/
CONF
);
for my $c (['/one.html', 'file in one bucket'], ['/m/one.html', 'file in 8000-byte buckets'],
           ['/big.html', '1 MiB file'], ['/cl.cgi', 'CGI that sends no body for HEAD'],
           ['/p/one.html', 'mod_proxy_http'], ['/p/big.html', 'mod_proxy_http, 1 MiB']) {
    my ($path, $name) = @$c;
    my @ae = ('Accept-Encoding: zstd');
    my $g = $h->get($path, headers => \@ae);
    my $hd = $h->get($path, method => 'HEAD', headers => \@ae);
    is($g->header('Content-Encoding'), 'zstd', "$name: GET is zstd");
    is(join(' | ', map { $hd->header($_) // '-' } qw(Content-Encoding Vary ETag)),
       join(' | ', map { $g->header($_) // '-' } qw(Content-Encoding Vary ETag)),
       "$name: HEAD has the Content-Encoding, Vary and ETag of GET");
    my ($hl, $gl) = ($hd->header('Content-Length'), $g->header('Content-Length'));
    ok(!defined $hl || (defined $gl && $hl eq $gl),
       "$name: HEAD has no Content-Length or the one of GET")
        or diag('HEAD ' . $hl . ', GET ' . ($gl // 'none'));
    my $raw = $h->stream_get($path, method => 'HEAD', headers => \@ae);
    is($raw->{code} . ' ' . length($raw->{raw}), '200 0', "$name: HEAD sends no body");
}
$h->stop;

# A context that cannot be made leaves the response as it is.
SKIP: {
    skip 'no C compiler for the libzstd stand-in', 9 unless system('cc --version >/dev/null 2>&1') == 0;
    my $dir = tempdir('shim-XXXXXXXX', DIR => $ENV{ZT_TMP} || File::Spec->tmpdir, CLEANUP => 1);
    write_file("$dir/shim.c", "#include <stddef.h>\nvoid *ZSTD_createCCtx(void) { return NULL; }\n");
    system("cc -shared -fPIC -o $dir/shim.so $dir/shim.c") == 0 or die "shim build failed";
    my $f = start_httpd(
        modules => ['proxy', 'proxy_http'],
        env => { LD_PRELOAD => "$dir/shim.so" },
        files => { 'big.html' => $big, 'b/big.html' => $big },
        scripts => { 'x.cgi' => "print \"Content-Type: text/html\\r\\n\\r\\n\";\nprint \"x\" x 50000;\n" },
        conf => <<'CONF',
SetOutputFilter ZSTD_COMPRESS
<Location /b/>
    SetEnv no-zstd 1
</Location>
ProxyPass /p/ http://127.0.0.1:__PORT__/b/
CONF
    );
    my $etag = $f->get('/big.html')->header('ETag');
    for my $c (['/big.html', $big, 'default handler'], ['/x.cgi', 'x' x 50000, 'CGI'],
               ['/p/big.html', $big, 'mod_proxy_http']) {
        my ($path, $body, $name) = @$c;
        $r = $f->get($path, headers => ['Accept-Encoding: zstd'], timeout => 10);
        is($r->{code} . ' ' . $r->{curl} . ' ' . ($r->header('Content-Encoding') // 'identity'),
           '200 0 identity', "no context, $name: 200, uncompressed") or diag($r->{err});
        ok($r->{body} eq $body, "no context, $name: the whole body");
    }
    $r = $f->get('/big.html', headers => ['Accept-Encoding: zstd']);
    is(($r->header('ETag') // 'none') . ' ' . ($r->header('Content-Length') // 'none'),
       "$etag " . length($big), 'no context: ETag and Content-Length stay');
    like($r->header('Vary') // '', qr/Accept-Encoding/, 'no context: Vary');
    is(scalar(() = $f->error_log =~ /AH30309: \[CREATE_CTX\] ZSTD_createCCtx\(\) failed/g), 4,
       'no context: the error log says why, once per response');
}

# A module that passes a FLUSH or data after the EOS.
SKIP: {
    my $apxs = $ENV{ZT_APXS} || dirname($ENV{ZT_HTTPD}) . '/apxs';
    skip "no apxs at $apxs", 15 unless -x $apxs;
    my $dir = tempdir('mod-XXXXXXXX', DIR => $ENV{ZT_TMP} || File::Spec->tmpdir, CLEANUP => 1);
    write_file("$dir/mod_zt_after_eos.c", <<'C');
#include "httpd.h"
#include "http_config.h"
#include "http_protocol.h"
#include "util_filter.h"

static apr_status_t fail_after_eos(ap_filter_t *f, apr_bucket_brigade *bb)
{
    apr_bucket *b;

    if (f->ctx) {
        apr_brigade_cleanup(bb);
        return APR_ECONNABORTED;
    }
    for (b = APR_BRIGADE_FIRST(bb); b != APR_BRIGADE_SENTINEL(bb); b = APR_BUCKET_NEXT(b)) {
        if (APR_BUCKET_IS_EOS(b)) {
            f->ctx = f;
        }
    }
    return ap_pass_brigade(f->next, bb);
}

static void pass(request_rec *r, apr_bucket *b)
{
    apr_bucket_brigade *bb = apr_brigade_create(r->pool,
                                                r->connection->bucket_alloc);

    APR_BRIGADE_INSERT_TAIL(bb, b);
    ap_pass_brigade(r->output_filters, bb);
}

/* The body, then the EOS alone, then a FLUSH (?flush), a FLUSH whose pass
 * below fails (?flushfail), a second EOS (?eos) or more data.
 */
static int after_eos_handler(request_rec *r)
{
    apr_bucket_alloc_t *ba = r->connection->bucket_alloc;

    if (!r->handler || strcmp(r->handler, "zt-after-eos") != 0) {
        return DECLINED;
    }
    ap_set_content_type(r, "text/plain");
    if (r->args && strcmp(r->args, "flushfail") == 0) {
        ap_add_output_filter("ZT_FAIL_AFTER_EOS", NULL, r, r->connection);
    }
    pass(r, apr_bucket_immortal_create("body\n", 5, ba));
    pass(r, apr_bucket_eos_create(ba));
    if (r->args && strncmp(r->args, "flush", 5) == 0) {
        pass(r, apr_bucket_flush_create(ba));
    }
    else if (r->args && strcmp(r->args, "eos") == 0) {
        pass(r, apr_bucket_eos_create(ba));
    }
    else {
        pass(r, apr_bucket_immortal_create("more\n", 5, ba));
    }
    return OK;
}

static void register_hooks(apr_pool_t *p)
{
    ap_register_output_filter("ZT_FAIL_AFTER_EOS", fail_after_eos, NULL,
                              AP_FTYPE_CONTENT_SET + 1);
    ap_hook_handler(after_eos_handler, NULL, NULL, APR_HOOK_MIDDLE);
}

module AP_MODULE_DECLARE_DATA zt_after_eos_module = {
    STANDARD20_MODULE_STUFF, NULL, NULL, NULL, NULL, NULL, register_hooks
};
C
    system("cd '$dir' && '$apxs' -c mod_zt_after_eos.c > build.log 2>&1") == 0
        or die "apxs failed:\n" . read_file("$dir/build.log");
    my $m = start_httpd(conf => "LoadModule zt_after_eos_module $dir/.libs/mod_zt_after_eos.so\n"
                              . "SetOutputFilter ZSTD_COMPRESS\n"
                              . "<Location /a>\n    SetHandler zt-after-eos\n</Location>\n");
    for my $q ('flush', 'data') {
        $r = $m->get("/a?$q", headers => ['Accept-Encoding: zstd'], timeout => 10);
        is($r->{code} . ' ' . ($r->header('Content-Encoding') // 'identity'), '200 zstd',
           "$q after the EOS: 200 zstd") or diag($r->{err});
        is(zstd_decode($r->{body}), "body\n", "$q after the EOS: the body before the EOS decodes");
    }
    is($m->get('/a?data')->{code}, 200, 'after the EOS: the server still answers');
    unlike($m->error_log, qr/exit signal/, 'after the EOS: no child crashed');

    # With ZstdContextCache a context goes back once, here after a second EOS
    # and after a FLUSH that follows the EOS and fails below. Each child's
    # trace reads kept, then reused and kept for each later response.
    my $c = start_httpd(loglevel => 'info zstd:trace1',
                        conf => "LoadModule zt_after_eos_module $dir/.libs/mod_zt_after_eos.so\n"
                              . "SetOutputFilter ZSTD_COMPRESS\nZstdContextCache 1\n"
                              . "<Location /a>\n    SetHandler zt-after-eos\n</Location>\n");
    for my $q ('eos', 'flushfail', 'eos') {
        $r = $c->get("/a?$q", headers => ['Accept-Encoding: zstd'], timeout => 10);
        is($r->{code} . ' ' . ($r->header('Content-Encoding') // 'identity'), '200 zstd',
           "ZstdContextCache, $q after the EOS: 200 zstd") or diag($r->{err});
        is(zstd_decode($r->{body}), "body\n", "ZstdContextCache, $q after the EOS: decodes");
    }
    my %by;
    push @{$by{$_->[0]}}, $_->[1] for $c->cache_events;
    my @kept = grep { $_ eq 'kept' } map { @$_ } values %by;
    ok(@kept == 3 && !grep({ "@$_" !~ /^kept(?: reused kept)*$/ } values %by),
       'ZstdContextCache, after the EOS: each context went back once') or diag(explain(\%by));
    is($c->get('/a?data')->{code}, 200, 'ZstdContextCache, after the EOS: the server still answers');
    unlike($c->error_log, qr/exit signal/, 'ZstdContextCache, after the EOS: no child crashed');
}

done_testing();
