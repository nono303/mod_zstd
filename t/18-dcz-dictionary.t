# dcz: the dictionary at its URI, and where in the request it is served.

use strict;
use warnings;

use Test::More;
use Digest::MD5 qw(md5_hex);
use Digest::SHA qw(sha256_hex);
use File::Temp qw(tempdir);
use IO::Socket::INET;
use POSIX ();
use ZstdTest;

my $dir = tempdir('dcz-XXXXXXXX', DIR => $ENV{ZT_TMP} || File::Spec->tmpdir,
                  CLEANUP => 1);
my $dict = gen_text(200_000, 41);
my $hex = sha256_hex($dict);
write_file("$dir/site-$hex.dict", $dict);
my $etag = '"' . substr($hex, 0, 16) . '"';

my $other = gen_text(150_000, 42);
my $other_hex = sha256_hex($other);
write_file("$dir/other-$other_hex.dict", $other);

my $own = "the site's own file\n";
my $page = gen_text(20_000, 43);

my $closed = do {
    my $sock = IO::Socket::INET->new(Listen => 1, LocalAddr => '127.0.0.1',
                                     LocalPort => 0, Proto => 'tcp')
        or die "bind: $!";
    my $port = $sock->sockport;
    close($sock);
    $port;
};

sub vhost {
    my ($name, $body) = @_;
    return "<VirtualHost 127.0.0.1:__PORT__>\n    ServerName $name\n"
         . "$body</VirtualHost>\n";
}

my $conf = "ZstdDczDictionary $dir/site-$hex.dict\n"
    . "<Directory \"__ROOT__/htdocs/ssi\">\n"
    . "    Options +Includes\n    AddType text/html .shtml\n"
    . "    AddOutputFilter INCLUDES .shtml\n</Directory>\n"
    . vhost('plain.test', '')
    . vhost('deny.test', "    <Location />\n        Require all denied\n"
                       . "    </Location>\n")
    . vhost('auth.test', "    <Location />\n        AuthType Basic\n"
                       . "        AuthName dcz\n"
                       . "        AuthBasicProvider file\n"
                       . "        AuthUserFile __ROOT__/conf/nobody\n"
                       . "        Require valid-user\n    </Location>\n")
    . vhost('proxy.test', "    ProxyPass / http://127.0.0.1:$closed/\n")
    . vhost('rewrite.test', "    RewriteEngine On\n    RewriteRule ^ - [F]\n")
    . vhost('remoteip.test', "    RemoteIPHeader X-Forwarded-For\n"
                           . "    RemoteIPInternalProxy 127.0.0.1\n"
                           . "    CustomLog __ROOT__/logs/remoteip_log "
                           . "\"%a %U %>s\"\n")
    . vhost('errdoc.test', "    ErrorDocument 404 /zstd-dcz-dictionary\n")
    . vhost('headers.test', "    Header always set X-Vhost yes\n"
                          . "    Header set X-Early yes early\n"
                          . "    Header always set Cache-Control no-store early\n"
                          . "    <Location /zstd-dcz-dictionary>\n"
                          . "        Header set X-Location yes\n"
                          . "    </Location>\n")
    . vhost('off.test', "    ZstdDcz Off\n")
    . vhost('locoff.test', "    <Location />\n        ZstdDcz Off\n"
                         . "    </Location>\n")
    . vhost('uri.test', "    ZstdDczDictionaryURI /dcz/dict.bin\n")
    . vhost('own.test', "    ZstdDczDictionary $dir/other-$other_hex.dict\n");

my $s = start_httpd(
    modules => [qw(proxy proxy_http rewrite remoteip include auth_basic
                   authn_core authn_file authz_user)],
    files => {
        'page.html' => $page,
        'zstd-dcz-dictionary' => $own,
        'ssi/page.shtml' => "before\n<!--#include virtual=\"/zstd-dcz-dictionary\" -->\nafter\n",
    },
    conf => $conf,
);

sub host { ("Host: $_[0]", @_[1 .. $#_]) }

# A request with any method; curl's -X does not change what it sends after
# the request line.
sub req {
    my ($srv, $method, $path, %opt) = @_;
    my $tmp = tempdir('req-XXXXXXXX', DIR => $srv->root, CLEANUP => 0);
    my @cmd = ('curl', '-sS', ($srv->h2c && !$opt{http1}) ? '--http2-prior-knowledge'
                                                           : '--http1.1',
               '-X', $method, '-D', "$tmp/h", '-o', "$tmp/b", '-w', '%{http_code}',
               '--max-time', 20);
    push @cmd, '-H', $_ for @{$opt{headers} || []};
    push @cmd, @{$opt{args} || []};
    push @cmd, $opt{url} || $srv->url($path);
    my $pid = open(my $fh, '-|') // die "fork: $!";
    if ($pid == 0) {
        open(STDERR, '>', "$tmp/e");
        exec(@cmd) or POSIX::_exit(127);
    }
    local $/;
    my $code = <$fh>;
    close($fh);
    my %h;
    my @blocks = split(/\r\n\r\n/, -e "$tmp/h" ? read_file("$tmp/h") : '');
    for my $line (split(/\r\n/, @blocks ? $blocks[-1] : '')) {
        push @{$h{lc $1}}, $2 if $line =~ /^([^:\s]+):\s*(.*)$/;
    }
    return bless { code => $code + 0, headers => \%h,
                   body => -e "$tmp/b" ? read_file("$tmp/b") : '' },
                 'ZstdTest::Response';
}

my $r = $s->get('/zstd-dcz-dictionary');
is($r->{code}, 200, 'GET: 200');
is($r->header('Content-Type'), 'application/octet-stream', 'GET: application/octet-stream');
is($r->header('Content-Length'), length($dict), 'GET: Content-Length is the file size');
is(sha256_hex($r->{body}), $hex, 'GET: the body is the file');
is($r->header('Content-Encoding'), undef, 'GET: no Content-Encoding');
is($r->header('ETag'), $etag, 'GET: the ETag is the start of the hash');
is($r->header('Use-As-Dictionary'), 'match="/*"', 'GET: Use-As-Dictionary');
is($r->header('Cache-Control'), 'public, max-age=31536000', 'GET: Cache-Control');
is($r->header('Vary'), 'Accept-Encoding', 'GET: Vary');

$r = $s->get('/zstd-dcz-dictionary', method => 'HEAD');
is($r->{code}, 200, 'HEAD: 200');
is($r->header('Content-Length'), length($dict), 'HEAD: Content-Length');
is($r->header('ETag'), $etag, 'HEAD: ETag');
$r = $s->stream_get('/zstd-dcz-dictionary', method => 'HEAD');
is($r->{code} . ' ' . length($r->{raw}), '200 0', 'HEAD: no body on the wire');

$r = $s->get("/zstd-dcz-dictionary?h=" . substr($hex, 0, 16));
is(sha256_hex($r->{body}), $hex, 'a query string does not change the answer');

my $zr = $s->get('/zstd-dcz-dictionary', headers => ['Accept-Encoding: zstd']);
my $zst = $zr->{body};
my $zetag = '"' . substr($hex, 0, 16) . '-' . substr(md5_hex($zst), 0, 8) . '"';
is($zr->{code}, 200, 'zstd: 200');
is($zr->header('Content-Encoding'), 'zstd', 'zstd: Content-Encoding zstd');
is($zr->header('Content-Length'), length($zst), 'zstd: Content-Length of the copy');
ok(length($zst) < length($dict) / 2, 'zstd: the copy is smaller');
is(sha256_hex(zstd_decode($zst) // ''), $hex, 'zstd: the copy decodes to the file');
is($zr->header('ETag'), $zetag, 'zstd: its own strong ETag');
is($zr->header('Vary'), 'Accept-Encoding', 'zstd: Vary');
is($zr->header('Use-As-Dictionary'), 'match="/*"', 'zstd: Use-As-Dictionary');
my ($frame) = eval { zstd_frames($zst) };
ok($frame && $frame->{checksum}, 'zstd: the copy has a checksum');
is($frame && $frame->{content_size}, length($dict), 'zstd: the copy gives its size');
{
    my $tmp = tempdir('lvl-XXXXXXXX', DIR => $ENV{ZT_TMP} || File::Spec->tmpdir,
                      CLEANUP => 1);
    write_file("$tmp/d", $dict);
    system('zstd', '-q', '-12', '-f', '-o', "$tmp/d.zst", "$tmp/d") == 0
        or die "zstd failed";
    is(md5_hex($zst), md5_hex(read_file("$tmp/d.zst")),
       'zstd: the copy is the same as zstd -12 makes');
}

$r = $s->get('/zstd-dcz-dictionary', headers => ['Accept-Encoding: gzip, zstd;q=0.5']);
is($r->header('Content-Encoding'), 'zstd', 'any q above 0 for zstd gets the zstd copy');
for my $ae ('zstd;q=0', 'gzip', 'identity') {
    $r = $s->get('/zstd-dcz-dictionary', headers => ["Accept-Encoding: $ae"]);
    is(sha256_hex($r->{body}) . ' ' . ($r->header('Content-Encoding') // 'none'),
       "$hex none", "Accept-Encoding $ae gets the raw bytes");
}

$r = $s->get('/zstd-dcz-dictionary', method => 'HEAD',
             headers => ['Accept-Encoding: zstd']);
is(($r->header('Content-Encoding') // '') . ' ' . ($r->header('Content-Length') // '')
   . ' ' . ($r->header('ETag') // ''), "zstd " . length($zst) . " $zetag",
   'HEAD with zstd gets the headers of the zstd copy');

$r = $s->get('/zstd-dcz-dictionary', headers => ["If-None-Match: $etag"]);
is($r->{code}, 304, 'If-None-Match with the ETag: 304');
is($r->header('ETag'), $etag, 'the 304 has the ETag');
$r = $s->get('/zstd-dcz-dictionary',
             headers => ["If-None-Match: $zetag", 'Accept-Encoding: zstd']);
is($r->{code}, 304, 'If-None-Match with the zstd ETag and zstd: 304');
$r = $s->get('/zstd-dcz-dictionary',
             headers => ["If-None-Match: $etag", 'Accept-Encoding: zstd']);
is($r->{code}, 200, 'If-None-Match with the raw ETag and zstd: 200');
$r = $s->get('/zstd-dcz-dictionary', headers => ["If-None-Match: $zetag"]);
is($r->{code}, 200, 'If-None-Match with the zstd ETag without zstd: 200');

$r = $s->get('/zstd-dcz-dictionary', headers => ['Range: bytes=0-99']);
is($r->{code}, 206, 'Range: 206');
is($r->{body}, substr($dict, 0, 100), 'Range: the first 100 bytes');
is($r->header('Content-Range'), 'bytes 0-99/' . length($dict), 'Range: Content-Range');
$r = $s->get('/zstd-dcz-dictionary',
             headers => ['Range: bytes=10-29', 'Accept-Encoding: zstd']);
is($r->{code} . ' ' . $r->{body}, '206 ' . substr($zst, 10, 20),
   'Range on the zstd copy: its bytes');
$r = $s->get('/zstd-dcz-dictionary',
             headers => ['Range: bytes=0-99', 'If-Range: "0000000000000000"']);
is($r->{code}, 200, 'If-Range with another ETag: the whole file');

$r = req($s, 'POST', '/zstd-dcz-dictionary', args => ['--data-binary', 'x=1']);
is($r->{code}, 405, 'POST: 405');
like($r->header('Allow') // '', qr/^(?=.*\bGET\b)(?=.*\bHEAD\b)/, 'POST: Allow has GET and HEAD');
$r = req($s, 'PUT', '/zstd-dcz-dictionary', args => ['--data-binary', 'x']);
is($r->{code}, 405, 'PUT: 405');
$r = req($s, 'OPTIONS', '/zstd-dcz-dictionary');
is($r->{code}, 405, 'OPTIONS: 405');
$r = req($s, 'TRACE', '/zstd-dcz-dictionary', http1 => 1);
is($r->{code} . ' ' . ($r->header('Content-Type') // ''), '200 message/http',
   'TRACE: answered as TraceEnable says');
$r = req($s, 'GET', '/zstd-dcz-dictionary', args => ['--data-binary', 'a body']);
is($r->{code} . ' ' . sha256_hex($r->{body}), "200 $hex", 'a GET with a body is served');

for my $path ('/zstd-dcz-dictionary/', '/zstd-dcz-dictionaryx', '/zstd-dcz-dictionary/x',
              '/zstd-dcz-%64ictionary') {
    $r = $s->get($path);
    isnt(sha256_hex($r->{body}), $hex, "$path is not the dictionary");
}
$r = $s->get('/zstd-dcz-%64ictionary');
is($r->{code} . ' ' . $r->{body}, "200 $own",
   'another spelling of the URI goes the normal way');

# Answered in the quick handler: before translation, location and access.
for my $h (qw(deny auth proxy rewrite)) {
    $r = $s->get('/zstd-dcz-dictionary', headers => ["Host: $h.test"]);
    is($r->{code} . ' ' . sha256_hex($r->{body}), "200 $hex",
       "$h.test: the dictionary is served");
}
is($s->get('/page.html', headers => ['Host: deny.test'])->{code}, 403,
   'deny.test: Require all denied covers other paths');
is($s->get('/page.html', headers => ['Host: auth.test'])->{code}, 401,
   'auth.test: Require valid-user covers other paths');
is($s->get('/page.html', headers => ['Host: proxy.test'])->{code}, 503,
   'proxy.test: ProxyPass / covers other paths');
is($s->get('/page.html', headers => ['Host: rewrite.test'])->{code}, 403,
   'rewrite.test: the catch-all RewriteRule covers other paths');

$r = $s->get('/zstd-dcz-dictionary',
             headers => ['Host: remoteip.test', 'X-Forwarded-For: 203.0.113.7']);
is($r->{code}, 200, 'remoteip.test: served');
{
    my $log = '';
    for (1 .. 100) {
        $log = -e $s->root . '/logs/remoteip_log' ? read_file($s->root . '/logs/remoteip_log') : '';
        last if $log =~ /dictionary/;
        select(undef, undef, undef, 0.05);
    }
    like($log, qr{^203\.0\.113\.7 /zstd-dcz-dictionary 200$}m,
         'the access log has the address mod_remoteip found');
}

$r = $s->get('/zstd-dcz-dictionary', headers => ['Host: headers.test']);
is(sha256_hex($r->{body}), $hex, 'headers.test: served');
is(($r->header('X-Vhost') // '-') . ' ' . ($r->header('X-Location') // '-'), '- -',
   'Header directives do not apply to the dictionary');
is(($r->header('X-Early') // '-') . ' | ' . ($r->header('Cache-Control') // '-'),
   'yes | no-store, public, max-age=31536000',
   'headers.test: Header with early applies, so Cache-Control comes twice');
is($s->get('/page.html', headers => ['Host: headers.test'])->header('X-Vhost'), 'yes',
   'headers.test: Header applies to other paths');

# Only a client's own request.
$r = $s->get('/missing.html', headers => ['Host: errdoc.test']);
is($r->{code} . ' ' . $r->{body}, "404 $own",
   'ErrorDocument with the URI gives the site\'s own page');
$r = $s->get('/ssi/page.shtml');
like($r->{body}, qr/^before\n\Q$own\E/, 'an SSI include of the URI gets the site\'s own file');
unlike($r->{body}, qr/\Q${\ substr($dict, 0, 40)}\E/, 'an SSI include never gets the dictionary');

$r = $s->get('/zstd-dcz-dictionary', headers => ['Host: off.test']);
is($r->{code} . ' ' . $r->{body}, "200 $own", 'ZstdDcz Off at server level: not served');
$r = $s->get('/zstd-dcz-dictionary', headers => ['Host: locoff.test']);
is(sha256_hex($r->{body}), $hex, 'ZstdDcz Off in a Location: still served');

$r = $s->get('/dcz/dict.bin', headers => ['Host: uri.test']);
is($r->{code} . ' ' . sha256_hex($r->{body}), "200 $hex",
   'ZstdDczDictionaryURI moves it');
$r = $s->get('/zstd-dcz-dictionary', headers => ['Host: uri.test']);
is($r->{body}, $own, 'the default URI goes the normal way after ZstdDczDictionaryURI');

$r = $s->get('/zstd-dcz-dictionary', headers => ['Host: own.test']);
is(sha256_hex($r->{body}) . ' ' . $r->header('ETag'),
   "$other_hex \"" . substr($other_hex, 0, 16) . '"',
   'a virtual host serves its own file');
is(sha256_hex($s->get('/zstd-dcz-dictionary', headers => ['Host: plain.test'])->{body}),
   $hex, 'the other virtual hosts keep the main server\'s file');

my $p = start_httpd(
    modules => [qw(proxy proxy_http)],
    conf => "ZstdDczDictionary $dir/site-$hex.dict\nProxyRequests On\n"
          . "<Proxy *>\n    Require all granted\n</Proxy>\n",
);
$r = req($p, 'GET', '/', http1 => 1,
         args => ['--proxy', 'http://127.0.0.1:' . $p->port],
         url => 'http://other.invalid/zstd-dcz-dictionary');
isnt(sha256_hex($r->{body}), $hex, 'a forward proxy request for another host is not answered');
is(sha256_hex($p->get('/zstd-dcz-dictionary')->{body}), $hex,
   'the forward proxy serves its own dictionary');

my $n = start_httpd(files => { 'zstd-dcz-dictionary' => $own });
$r = $n->get('/zstd-dcz-dictionary', headers => ['Accept-Encoding: zstd']);
is($r->{code} . ' ' . $r->{body}, "200 $own", 'without a file the URI goes the normal way');

done_testing();
