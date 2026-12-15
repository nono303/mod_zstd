# Which requests get zstd, and what a zstd response looks like.

use strict;
use warnings;

use Test::More;
use File::Basename qw(dirname);
use File::Temp qw(tempdir);
use IO::Socket::INET;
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

# The port opens 0.5 s before mod_zstd logs its startup line here, and
# prefork starts its children 0.1 s apart.
SKIP: {
    my $apxs = $ENV{ZT_APXS} || dirname($ENV{ZT_HTTPD}) . '/apxs';
    skip 'no apxs', 3 unless -x $apxs;
    my $dir = tempdir('slow-XXXXXXXX', DIR => $ENV{ZT_TMP} || File::Spec->tmpdir, CLEANUP => 1);
    write_file("$dir/mod_zt_slow.c", <<'C');
#include <stdlib.h>
#include "httpd.h"
#include "http_config.h"
#include "ap_mpm.h"
#include "apr_time.h"

static int slow_pre_config(apr_pool_t *p, apr_pool_t *plog, apr_pool_t *ptemp)
{
    (void)p; (void)plog; (void)ptemp;
    if (getenv("ZT_SLOW_PRE_CONFIG")) {
        apr_sleep(apr_time_from_msec(500));
    }
    return OK;
}

static int slow_post_config(apr_pool_t *p, apr_pool_t *plog, apr_pool_t *ptemp,
                            server_rec *s)
{
    (void)p; (void)plog; (void)ptemp; (void)s;
    apr_sleep(apr_time_from_msec(500));
    return OK;
}

static void slow_child_status(server_rec *s, pid_t pid, ap_generation_t gen,
                              int slot, mpm_child_status state)
{
    (void)s; (void)pid; (void)gen; (void)slot;
    if (state == MPM_CHILD_STARTED) {
        apr_sleep(apr_time_from_msec(100));
    }
}

static void slow_hooks(apr_pool_t *p)
{
    (void)p;
    ap_hook_child_status(slow_child_status, NULL, NULL, APR_HOOK_MIDDLE);
    ap_hook_pre_config(slow_pre_config, NULL, NULL, APR_HOOK_REALLY_FIRST);
    ap_hook_post_config(slow_post_config, NULL, NULL, APR_HOOK_REALLY_FIRST);
}

module AP_MODULE_DECLARE_DATA zt_slow_module = {
    STANDARD20_MODULE_STUFF, NULL, NULL, NULL, NULL, NULL, slow_hooks
};
C
    system("cd '$dir' && '$apxs' -c mod_zt_slow.c > build.log 2>&1") == 0
        or die "apxs failed:\n" . read_file("$dir/build.log");
    my $slow = eval { start_httpd(conf => "LoadModule zt_slow_module $dir/.libs/mod_zt_slow.so\n") };
    ok($slow, 'start_httpd waits for the startup line') or diag($@);
    my @kids = $slow ? $slow->children : ();
    is(scalar(@kids), $slow && $slow->mpm eq 'prefork' ? 8 : 1, 'children waits for every MPM child');

    # Another socket holds the port. httpd fails to bind it 0.5 s after it
    # starts, and exits while start_httpd is reading the log.
    my $busy = IO::Socket::INET->new(Listen => 5, LocalAddr => '127.0.0.1', LocalPort => 0,
                                     Proto => 'tcp') or die "listen: $!";
    my ($free, $read) = (\&ZstdTest::_free_port, \&ZstdTest::read_file);
    my ($port, $late) = ($busy->sockport, 1);
    no warnings 'redefine';
    local *ZstdTest::_free_port = sub { my $p = $port || $free->(); $port = 0; return $p };
    local *ZstdTest::read_file = sub {
        my $log = $read->(@_);
        if ($late && $_[0] =~ m{/logs/(?:error_log|stderr)$}) {
            $late = 0;
            sleep(2);
        }
        return $log;
    };
    my $srv = eval { start_httpd(conf => "LoadModule zt_slow_module $dir/.libs/mod_zt_slow.so\n",
                                 env => { ZT_SLOW_PRE_CONFIG => 1 }) };
    ok($srv && $srv->port != $busy->sockport, 'start_httpd tries another port when httpd exits on one in use')
        or diag($@);
}

done_testing();
