# The counters behind ZstdFilterNote and the debug line: no division by
# zero, and no notes for a response that failed.

use strict;
use warnings;

use Test::More;
use ZstdTest;

my $s = start_httpd(
    modules => ['proxy', 'proxy_http'],
    files => { 'empty.html' => '', 'f.html' => gen_text(10_000) },
    loglevel => 'info zstd:debug',
    scripts => {
        'stream.cgi' => <<'CGI',
$| = 1;
$SIG{PIPE} = 'IGNORE';
print "Content-Type: text/html\r\n\r\n";
open(my $r, '<:raw', '/dev/urandom') or die;
for (1 .. 40) {
    read($r, my $buf, 65536);
    print $buf or exit 0;
    select(undef, undef, undef, 0.1);
}
CGI
    },
    conf => <<'CONF',
SetOutputFilter ZSTD_COMPRESS
SetEnvIf Request_URI ^/stream\.cgi no-zstd
ZstdFilterNote Input zstd_in
ZstdFilterNote Output zstd_out
ZstdFilterNote Ratio zstd_ratio
<Location /p/>
    ProxyPass http://127.0.0.1:__PORT__/
</Location>
CONF
);

my $proto = $s->protocol;
my $r = $s->get('/empty.html', headers => ['Accept-Encoding: zstd']);
is($r->{curl}, 0, 'empty body with LogLevel debug: response completes') or diag($r->{err});
is(zstd_decode($r->{body}), '', 'empty body with LogLevel debug: decodes');
my @log = $s->access_log(1);
like($log[0] // '', qr/^GET \/empty\.html \Q$proto\E\|200\|0\|\d+\|-$/,
     'empty body: input 0, ratio -');
like($s->error_log, qr/GET \/empty\.html \Q$proto\E \[c:15 w:\d+\] zstd_in:0 zstd_out:\d+ zstd_ratio:-/,
     'empty body: debug line');

# Through the proxy the EOS comes after the data, in its own brigade. The
# client resets the connection after the first 100 KB.
$r = $s->stream_get('/p/stream.cgi', headers => ['Accept-Encoding: zstd'], abort => 100_000);
is($r->header('Content-Encoding'), 'zstd', 'aborted response was zstd');
my ($line) = grep { m{^GET /p/stream\.cgi } } $s->access_log(3);
is($line, 'GET /p/stream.cgi HTTP/1.1|200|-|-|-', 'aborted response: no notes');

$r = $s->get('/f.html', headers => ['Accept-Encoding: zstd']);
is(zstd_decode($r->{body}), gen_text(10_000), 'server still answers');

done_testing();
