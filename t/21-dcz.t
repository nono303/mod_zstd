# dcz: negotiation, the RFC 9842 section 9.3.3 check, and the encoding.

use strict;
use warnings;

use Test::More;
use Cwd qw(realpath);
use Digest::SHA qw(sha256_hex);
use File::Temp qw(tempdir);
use MIME::Base64 qw(encode_base64);
use ZstdTest;

plan skip_all => 'needs /proc' unless -r "/proc/$$/status";

# The ZSTD_VERSION_NUMBER of the zstd.h the module was built with
my $built = $ENV{ZT_ZSTD_BUILD_VERSION};
if (!$built) {
    ($built) = `printf '#include <zstd.h>\\nZSTD_VERSION_NUMBER\\n' | cc -E -P - 2>/dev/null` =~ /^(\d+)\s*$/m;
}
die "cannot tell which zstd.h the module was built with\n" unless $built;
my $cblock = $built >= 10506 ? "ZstdTargetCBlockSize 2048" : '';

my $tmp = $ENV{ZT_TMP} || File::Spec->tmpdir;
my $dir = realpath(tempdir('dczd-XXXXXXXX', DIR => $tmp, CLEANUP => 1));

sub dictionary {
    my ($name, $data) = @_;
    my $hex = sha256_hex($data);
    my $file = "$dir/$name-$hex.dict";
    write_file($file, $data);
    return ($file, $hex, ':' . encode_base64(pack('H*', $hex), '') . ':');
}

my $dict = gen_text(200_000, 70);
my ($file, $hex, $ad) = dictionary('site', $dict);
my $page = substr($dict, 50_000, 30_000) . gen_text(5_000, 72);
my $chrome = 'Accept-Encoding: gzip, deflate, br, zstd, dcz';
my $magic = "\x5e\x2a\x4d\x18\x20\x00\x00\x00";

# The zstd frame of a dcz body, or a message.
sub frame_of {
    my ($data, $want_hex) = @_;
    return (undef, 'too short') if length($data) < 44;
    return (undef, 'bad magic') if substr($data, 0, 8) ne $magic;
    return (undef, 'bad hash') if substr($data, 8, 32) ne pack('H*', $want_hex // $hex);
    return (substr($data, 40), undef);
}

sub dcz_decode {
    my ($data, $dict_file, $want_hex) = @_;
    my ($frame, $err) = frame_of($data, $want_hex);
    return $err if defined $err;
    return 'decodes without the dictionary' if defined zstd_decode($frame);
    return zstd_decode($frame, $dict_file // $file) // "does not decode: $@";
}

my $acao = <<'CGI';
print "Content-Type: text/html\r\n";
print "Access-Control-Allow-Origin: $_\r\n" for split(/,/, $ENV{QUERY_STRING});
print "\r\n";
open(my $f, '<:raw', "$ENV{DOCUMENT_ROOT}/page.html") or die;
local $/;
print <$f>;
CGI

my $stream = <<'CGI';
$| = 1;
print "Content-Type: text/html\r\n\r\n";
open(my $f, '<:raw', "$ENV{DOCUMENT_ROOT}/page.html") or die;
local $/ = \7000;
while (my $piece = <$f>) {
    print $piece;
    select(undef, undef, undef, 0.02);
}
CGI

my $short = <<'CGI';
$| = 1;
print "Content-Type: text/html\r\nContent-Length: 40000\r\n\r\n";
open(my $f, '<:raw', "$ENV{DOCUMENT_ROOT}/page.html") or die;
local $/;
print substr(<$f>, 0, 20000);
select(undef, undef, undef, 0.3);
CGI

my $zst = do {
    my $d = tempdir('zst-XXXXXXXX', DIR => $tmp, CLEANUP => 1);
    write_file("$d/p", $page);
    system('zstd', '-q', '-19', '-f', '-o', "$d/p.zst", "$d/p") == 0 or die "zstd failed";
    read_file("$d/p.zst");
};

my $s = start_httpd(
    loglevel => 'info zstd:debug',
    files => {
        'page.html' => $page,
        'data.json' => $page,
        'data.bin' => $page,
        'off/page.html' => $page,
        'hdr/page.html' => $page,
        'hdra/page.html' => $page,
        'set/page.html' => $page,
        'static/page.html' => $page,
        'static/page.html.zst' => $zst,
        'cblock/page.html' => $page,
        'srvon/page.html' => $page,
    },
    scripts => { 'acao.cgi' => $acao, 'stream.cgi' => $stream, 'short.cgi' => $short },
    conf => <<"CONF",
ZstdDczDictionary $file
AddType application/json .json
AddOutputFilterByType ZSTD_COMPRESS text/html application/json
ZstdFilterNote Input zstd_in
ZstdFilterNote Output zstd_out
ZstdFilterNote Ratio zstd_ratio
SetEnv ap_trust_cgilike_cl 1
<Directory "__ROOT__/htdocs/off">
    ZstdDcz Off
</Directory>
<Directory "__ROOT__/htdocs/hdr">
    Header set Access-Control-Allow-Origin "https://a.example"
</Directory>
<Directory "__ROOT__/htdocs/hdra">
    Header always set Access-Control-Allow-Origin "https://a.example"
</Directory>
<Directory "__ROOT__/htdocs/set">
    SetOutputFilter ZSTD_COMPRESS
</Directory>
<Directory "__ROOT__/htdocs/static">
    ZstdStatic On
</Directory>
<Directory "__ROOT__/htdocs/cblock">
    $cblock
</Directory>
<VirtualHost 127.0.0.1:__PORT__>
    ServerName main.test
</VirtualHost>
<VirtualHost 127.0.0.1:__PORT__>
    ServerName early.test
    Header set Access-Control-Allow-Origin "https://a.example" early
</VirtualHost>
<VirtualHost 127.0.0.1:__PORT__>
    ServerName srvoff.test
    ZstdDcz Off
    <Directory "__ROOT__/htdocs/srvon">
        ZstdDcz On
    </Directory>
</VirtualHost>
CONF
);

sub get {
    my ($path, @headers) = @_;
    return $s->get($path, headers => \@headers);
}

sub coding { $_[0]->header('Content-Encoding') // 'none' }

# httpd writes Vary with or without a space after each comma.
sub vary { join(', ', split(/\s*,\s*/, $_[0]->header('Vary') // 'no Vary')) }

my $r = get('/page.html', $chrome, "Available-Dictionary: $ad");
is(coding($r), 'dcz', 'Chrome\'s Accept-Encoding and our hash: dcz');
is(substr($r->{body}, 0, 8), $magic, 'the body starts with the dcz magic');
is(substr($r->{body}, 8, 32), pack('H*', $hex), 'then the dictionary\'s SHA-256');
is(dcz_decode($r->{body}), $page, 'the frame decodes with the dictionary, and only with it');
my ($frame) = eval { zstd_frames(substr($r->{body}, 40)) };
ok($frame && $frame->{checksum}, 'the frame has a checksum');
is($frame && $frame->{content_size}, length($page), 'the frame gives the body\'s size');
is(vary($r), 'Accept-Encoding, Available-Dictionary', 'Vary names Available-Dictionary');
like($r->header('ETag') // '', qr/-dcz"$/, 'the ETag ends in -dcz');
is($r->header('Content-Length') // length($r->{body}), length($r->{body}),
   'Content-Length, when there is one, is the dcz body\'s');
my $dcz_len = length($r->{body});
my $z = get('/page.html', 'Accept-Encoding: zstd');
ok($dcz_len < length($z->{body}) / 2,
   "dcz is much smaller than zstd ($dcz_len against " . length($z->{body}) . ')');
my @log = $s->access_log(2);
like($log[-2] // '', qr/^GET \/page\.html \S+\|200\|${\ length($page)}\|$dcz_len\|(\d+)$/,
     'the output note counts the 40-byte header');
my ($ratio) = ($log[-2] // '') =~ /\|(\d+)$/;
is($ratio, int($dcz_len * 100 / length($page)), 'the ratio note counts the header');

is(coding(get('/page.html', 'Accept-Encoding: dcz', "Available-Dictionary: $ad")), 'dcz',
   'dcz alone gets dcz');
is(coding(get('/page.html', 'Accept-Encoding: dcz, zstd;q=0.5', "Available-Dictionary: $ad")),
   'dcz', 'a higher q for dcz gets dcz');
is(coding(get('/page.html', 'Accept-Encoding: zstd, dcz;q=0.5', "Available-Dictionary: $ad")),
   'zstd', 'a lower q for dcz than for zstd gets zstd');
is(coding(get('/page.html', 'Accept-Encoding: zstd, dcz;q=0', "Available-Dictionary: $ad")),
   'zstd', 'dcz;q=0 gets zstd');
is(coding(get('/page.html', 'Accept-Encoding: dcz;q=0, gzip', "Available-Dictionary: $ad")),
   'none', 'dcz;q=0 without zstd gets neither');
is(coding(get('/page.html', 'Accept-Encoding: br, dcz;q=0.5', "Available-Dictionary: $ad")),
   'dcz', 'dcz is not weighed against br');
is(coding(get('/page.html', 'Accept-Encoding: DCZ, ZSTD', "Available-Dictionary: $ad")), 'dcz',
   'coding names in any case');
is(coding(get('/page.html', $chrome, (map { "X-Filler-$_: $_" } 1 .. 25),
              "Available-Dictionary: $ad")),
   'dcz', 'Available-Dictionary after 25 other headers');

$r = get('/page.html', $chrome);
is(coding($r), 'zstd', 'no Available-Dictionary gets zstd');
is(vary($r), 'Accept-Encoding, Available-Dictionary',
   'no Available-Dictionary: Vary still names it');
is(coding(get('/page.html', $chrome, 'Available-Dictionary: :'
              . encode_base64(pack('H*', sha256_hex('other')), '') . ':')),
   'zstd', 'another hash gets zstd');
(my $bare = $ad) =~ s/://g;
is(coding(get('/page.html', $chrome, "Available-Dictionary: $bare")), 'zstd',
   'a hash without the colons gets zstd');
is(coding(get('/page.html', $chrome, "Available-Dictionary:  $ad\t")), 'dcz',
   'spaces around the value do not matter');
(my $url = $ad) =~ tr{+/}{-_};
SKIP: {
    skip 'the hash has no + or / to change', 1 if $url eq $ad;
    is(coding(get('/page.html', $chrome, "Available-Dictionary: $url")), 'zstd',
       'base64url gets zstd');
}
(my $nopad = $ad) =~ s/=:$/:/;
is(coding(get('/page.html', $chrome, "Available-Dictionary: $nopad")), 'zstd',
   'a hash without padding gets zstd');
is(coding(get('/page.html', $chrome, "Available-Dictionary: $ad", "Available-Dictionary: $ad")),
   'zstd', 'two Available-Dictionary lines get zstd');
is(coding(get('/page.html', $chrome, "Available-Dictionary: $ad, $ad")), 'zstd',
   'two hashes in one line get zstd');

# RFC 9842 section 9.3.3
my %cors = (
    'Sec-Fetch-Site same-origin' => [dcz => 'Sec-Fetch-Site: same-origin', 'Sec-Fetch-Mode: no-cors'],
    'cross-site without Sec-Fetch-Mode' => [dcz => 'Sec-Fetch-Site: cross-site'],
    'cross-site navigate' => [dcz => 'Sec-Fetch-Site: cross-site', 'Sec-Fetch-Mode: navigate'],
    'same-site and mode same-origin' => [dcz => 'Sec-Fetch-Site: same-site', 'Sec-Fetch-Mode: same-origin'],
    'cross-site no-cors' => [zstd => 'Sec-Fetch-Site: cross-site', 'Sec-Fetch-Mode: no-cors'],
    'cross-site cors without Access-Control-Allow-Origin' =>
        [zstd => 'Sec-Fetch-Site: cross-site', 'Sec-Fetch-Mode: cors', 'Origin: https://a.example'],
    'cross-site cors without Origin' => [zstd => 'Sec-Fetch-Site: cross-site', 'Sec-Fetch-Mode: cors'],
    'two Sec-Fetch-Site lines' => [zstd => 'Sec-Fetch-Site: same-origin', 'Sec-Fetch-Site: same-origin'],
    'two Sec-Fetch-Mode lines' => [zstd => 'Sec-Fetch-Site: cross-site', 'Sec-Fetch-Mode: navigate',
                                   'Sec-Fetch-Mode: navigate'],
    'Sec-Fetch-Site with two values' => [zstd => 'Sec-Fetch-Site: same-origin, same-origin'],
);
for my $name (sort keys %cors) {
    my ($want, @h) = @{$cors{$name}};
    is(coding(get('/page.html', $chrome, "Available-Dictionary: $ad", @h)), $want, "$name: $want");
}

my @cross = ($chrome, "Available-Dictionary: $ad", 'Sec-Fetch-Site: cross-site',
             'Sec-Fetch-Mode: cors');
my %allow = (
    '"*" and an Origin' => [dcz => '*', 'Origin: https://a.example'],
    '"*" and no Origin' => [zstd => '*'],
    'the request\'s origin' => [dcz => 'https://a.example', 'Origin: https://a.example'],
    'another origin' => [zstd => 'https://b.example', 'Origin: https://a.example'],
    'two Access-Control-Allow-Origin lines' =>
        [zstd => 'https://a.example,https://a.example', 'Origin: https://a.example'],
    'two Origin lines' => [zstd => '*', 'Origin: https://a.example', 'Origin: https://a.example'],
);
for my $name (sort keys %allow) {
    my ($want, $q, @h) = @{$allow{$name}};
    $r = get("/acao.cgi?$q", @cross, @h);
    is(coding($r), $want, "cross-site cors, Access-Control-Allow-Origin from the script, $name: $want");
}
is(dcz_decode(get('/acao.cgi?*', @cross, 'Origin: https://a.example')->{body}), $page,
   'a CGI response with dcz decodes');
for my $d ('hdr', 'hdra') {
    $r = get("/$d/page.html", @cross, 'Origin: https://a.example');
    my $how = $d eq 'hdr' ? 'Header set' : 'Header always set';
    is(($r->header('Access-Control-Allow-Origin') // '-') . ' ' . coding($r),
       'https://a.example zstd',
       "Access-Control-Allow-Origin from $how is set after the filter decides: zstd");
}
$r = get('/page.html', 'Host: early.test', @cross, 'Origin: https://a.example');
is(($r->header('Access-Control-Allow-Origin') // '-') . ' ' . coding($r),
   'https://a.example dcz', 'Access-Control-Allow-Origin from Header early set: dcz');

$r = get('/off/page.html', $chrome, "Available-Dictionary: $ad");
is(coding($r) . ' ' . vary($r), 'zstd Accept-Encoding',
   'ZstdDcz Off in a directory: zstd and a Vary without Available-Dictionary');
$r = get('/srvon/page.html', 'Host: srvoff.test', $chrome, "Available-Dictionary: $ad");
is(coding($r) . ' ' . vary($r), 'zstd Accept-Encoding',
   'ZstdDcz On in a directory of a server that does not serve the dictionary: zstd');
$r = get('/page.html', 'Host: srvoff.test', $chrome, "Available-Dictionary: $ad");
is(coding($r) . ' ' . vary($r), 'zstd Accept-Encoding',
   'a server with ZstdDcz Off: zstd and a Vary without Available-Dictionary');

$r = get('/data.json', $chrome, "Available-Dictionary: $ad");
is(coding($r) . ' ' . (dcz_decode($r->{body}) eq $page ? 'decodes' : 'bad'), 'dcz decodes',
   'JSON gets dcz too');
$r = get('/data.bin', $chrome, "Available-Dictionary: $ad");
is(coding($r) . ' ' . vary($r), 'none no Vary',
   'a type the filter does not see is left alone');

$r = $s->stream_get('/page.html', method => 'HEAD', headers => [$chrome, "Available-Dictionary: $ad"]);
is(coding($r) . ' ' . length($r->{raw}), 'dcz 0', 'HEAD: dcz and no body on the wire');

my $lm = $s->get('/set/page.html')->header('Last-Modified');
$r = get('/set/page.html', $chrome, "Available-Dictionary: $ad", "If-Modified-Since: $lm");
is($r->{code}, 304, 'If-Modified-Since: 304');
like(($r->header('ETag') // '') . ' ' . coding($r), qr/-dcz" dcz$/,
     'the 304 has the dcz ETag and coding');
is(vary($r), 'Accept-Encoding, Available-Dictionary', 'the 304 names Available-Dictionary');

$r = get('/static/page.html', $chrome, "Available-Dictionary: $ad");
is(coding($r) . ' ' . $r->{body}, "zstd $zst", 'a .zst from ZstdStatic wins over dcz');
is(vary($r), 'Accept-Encoding', 'the .zst needs no Available-Dictionary in Vary');

$r = get('/stream.cgi', $chrome, "Available-Dictionary: $ad");
is(dcz_decode($r->{body}), $page, 'a body in several pieces of unknown length decodes in full');

SKIP: {
    skip "built with zstd.h $built, which has no ZstdTargetCBlockSize", 1 unless $cblock;
    $r = get('/cblock/page.html', $chrome, "Available-Dictionary: $ad");
    ($frame) = eval { zstd_frames(substr($r->{body}, 40)) };
    my ($largest) = sort { $b <=> $a } map { $_->{size} } @{$frame ? $frame->{blocks} : []};
    ok(coding($r) eq 'dcz' && dcz_decode($r->{body}) eq $page && ($largest // 1e9) < 4096,
       "ZstdTargetCBlockSize applies to dcz (largest block " . ($largest // '-') . ')');
}

$r = get('/short.cgi', $chrome, "Available-Dictionary: $ad");
is($r->{curl}, $s->h2c ? 92 : 18, 'a body shorter than its Content-Length: the response ends early');
like($s->error_log_until(qr/shorter than its Content-Length/),
     qr/Response body is shorter than its Content-Length of 40000/,
     'a body shorter than its Content-Length: the error log line');

my $log = $s->error_log_until(qr/GET \/page\.html.*w:/);
my ($wk) = $log =~ /mod_zstd cl:\d+, wk:(\d+)/;
# httpd logs the debug line after the response has gone out.
get('/page.html?workers-dcz', $chrome, "Available-Dictionary: $ad");
get('/page.html?workers-zstd', 'Accept-Encoding: zstd');
$log = $s->error_log_until(qr/workers-dcz .*workers-zstd |workers-zstd .*workers-dcz /s);
my ($dcz_w) = $log =~ /\?workers-dcz \S+ (\[c:\d+ w:\d+\])/;
my ($zstd_w) = $log =~ /\?workers-zstd \S+ (\[c:\d+ w:\d+\])/;
is($dcz_w, '[c:15 w:0]', 'a dcz frame uses no worker threads');
is($zstd_w, "[c:15 w:$wk]", 'a zstd frame still uses the workers set at startup');

my $n = start_httpd(files => { 'page.html' => $page },
                    conf => "SetOutputFilter ZSTD_COMPRESS\n");
$r = $n->get('/page.html', headers => [$chrome, "Available-Dictionary: $ad"]);
is(coding($r) . ' ' . vary($r), 'zstd Accept-Encoding',
   'without a file: zstd and a Vary without Available-Dictionary');
$n->stop;

# Names: the bytes count, not the case or the claim.
my $upper = "$dir/upper-" . uc($hex) . '.dict';
write_file($upper, $dict);
my $claimed = sha256_hex('not the dictionary');
write_file("$dir/wrong-$claimed.dict", $dict);
my $claimed_ad = ':' . encode_base64(pack('H*', $claimed), '') . ':';
for my $case ([$upper, $ad, 'dcz', 'an upper case name gives dcz for the hash'],
              ["$dir/wrong-$claimed.dict", $ad, 'zstd',
               'a wrong name gives zstd to a client with the real hash'],
              ["$dir/wrong-$claimed.dict", $claimed_ad, 'dcz',
               'a wrong name gives dcz to a client with the claimed hash']) {
    my ($f, $h, $want, $name) = @$case;
    my $t = start_httpd(files => { 'page.html' => $page },
                        conf => "ZstdDczDictionary $f\nSetOutputFilter ZSTD_COMPRESS\n");
    $r = $t->get('/page.html', headers => [$chrome, "Available-Dictionary: $h"]);
    is(coding($r), $want, $name);
    $t->stop;
}

# A dictionary from zstd --train is used as raw content.
SKIP: {
    my $samples = tempdir('train-XXXXXXXX', DIR => $tmp, CLEANUP => 1);
    for my $i (1 .. 300) {
        write_file("$samples/s$i.html", "<html><head><title>page $i</title></head><body>\n"
                   . gen_text(1500, 100 + $i) . "</body></html>\n");
    }
    system("zstd -q --train -r '$samples' --maxdict=32768 -o '$samples/../trained.dict' > /dev/null 2>&1") == 0
        or skip 'zstd --train failed', 2;
    my $trained = read_file("$samples/../trained.dict");
    is(substr($trained, 0, 4), "\x37\xa4\x30\xec", 'zstd --train wrote a dictionary header');
    my ($tfile, $thex, $tad) = dictionary('trained', $trained);
    my $tpage = read_file("$samples/s7.html");
    my $t = start_httpd(files => { 'page.html' => $tpage },
                        conf => "ZstdDczDictionary $tfile\nSetOutputFilter ZSTD_COMPRESS\n");
    $r = $t->get('/page.html', headers => [$chrome, "Available-Dictionary: $tad"]);
    my ($tframe, $err) = frame_of($r->{body}, $thex);
    my $raw = '';
    if (defined $tframe) {
        my $d = tempdir('raw-XXXXXXXX', DIR => $tmp, CLEANUP => 1);
        write_file("$d/f.zst", $tframe);
        $raw = `zstd -d -q -c --patch-from='$tfile' '$d/f.zst' 2>&1`;
    }
    is($raw, $tpage, 'a trained dictionary is used as raw content');
    $t->stop;
}

# The window: the level's own, raised to reach the dictionary, capped.
my $body = gen_text(100_000, 73);
my %window_scripts = ('body.cgi' => <<'CGI');
$| = 1;
print "Content-Type: text/html\r\n\r\n";
open(my $f, '<:raw', "$ENV{DOCUMENT_ROOT}/body.txt") or die;
local $/ = \16384;
print while <$f>;
CGI
sub window {
    my ($level, $f, $h, $wad) = @_;
    my $w = start_httpd(files => { 'body.txt' => $body }, scripts => \%window_scripts,
                        conf => "ZstdDczDictionary $f\nSetOutputFilter ZSTD_COMPRESS\n"
                              . "ZstdCompressionLevel $level\n");
    my $wr = $w->get('/body.cgi', headers => [$chrome, "Available-Dictionary: $wad"]);
    $w->stop;
    my ($wf) = frame_of($wr->{body}, $h);
    return 'not dcz' unless defined $wf;
    return 'does not decode' unless (zstd_decode($wf, $f) // '') eq $body;
    my ($fr) = zstd_frames($wf);
    return $fr->{window};
}
is(window(1, $file, $hex, $ad), 512 << 10, 'level 1, 200 KB file, unknown length: 512 KiB window');
is(window(19, $file, $hex, $ad), 8 << 20, 'level 19: 8 MiB window');
is(window(22, $file, $hex, $ad), 8 << 20, 'level 22: 8 MiB window');
my ($big_file, $big_hex, $big_ad) = dictionary('big', gen_text(13 << 20, 74));
is(window(1, $big_file, $big_hex, $big_ad), 16 << 20,
   'level 1, 13 MiB file: a 16 MiB window reaches all of it');

# A CDict above 1.125 MiB is attached; below that libzstd chooses.
my ($mem_file, $mem_hex, $mem_ad) = dictionary('mem', gen_text(1 << 20, 75));
my $mem_body = gen_text(20_000, 76);
sub dcz_frame_at {
    my ($level, %opt) = @_;
    my $m = start_httpd(one_child => 1, files => { 'mem.html' => $mem_body }, env => $opt{env},
                        conf => "ZstdDczDictionary $mem_file\nSetOutputFilter ZSTD_COMPRESS\n"
                              . "ZstdCompressionLevel $level\n");
    $m->get('/mem.html');
    my @kids = $m->children;
    die "expected one MPM child, found @kids\n" unless @kids == 1;
    write_file("/proc/$kids[0]/clear_refs", '5');
    my $mr = $m->get('/mem.html', headers => [$chrome, "Available-Dictionary: $mem_ad"]);
    my $status = read_file("/proc/$kids[0]/status");
    my ($hwm) = $status =~ /^VmHWM:\s+(\d+) kB/m;
    my ($rss) = $status =~ /^VmRSS:\s+(\d+) kB/m;
    $m->stop;
    my ($mf, $err) = frame_of($mr->{body}, $mem_hex);
    return (undef, $err) unless defined $mf;
    return (undef, 'does not decode') unless (zstd_decode($mf, $mem_file) // '') eq $mem_body;
    return ($mf, $hwm - $rss);
}
my (undef, $kb) = dcz_frame_at(19, env => { MALLOC_MMAP_THRESHOLD_ => 131072 });
ok(defined $kb && $kb =~ /^\d+$/ && $kb < 8 << 10,
   "level 19, 1 MiB file, 20 KB body: the CDict is attached (" . ($kb // '-') . ' kB above VmRSS)');

SKIP: {
    skip 'no C compiler for the reference frames', 4
        unless system('cc --version >/dev/null 2>&1') == 0;
    my $c = tempdir('ref-XXXXXXXX', DIR => $tmp, CLEANUP => 1);
    write_file("$c/ref.c", <<'C');
#define ZSTD_STATIC_LINKING_ONLY
#include <zstd.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
static char *slurp(const char *path, size_t *len) {
    FILE *f = fopen(path, "rb"); char *p;
    if (!f) exit(2);
    fseek(f, 0, SEEK_END); *len = ftell(f); fseek(f, 0, SEEK_SET);
    p = malloc(*len);
    if (fread(p, 1, *len, f) != *len) exit(2);
    fclose(f);
    return p;
}
int main(int argc, char **argv) {
    if (argc < 6) {
        printf("%u\n", ZSTD_versionNumber());
        return 0;
    }
    size_t dlen, blen, n;
    char *d = slurp(argv[1], &dlen), *b = slurp(argv[2], &blen), *out;
    int level = atoi(argv[3]), pref = atoi(argv[4]), wlog = atoi(argv[5]);
    ZSTD_compressionParameters p = ZSTD_getCParams(level, 0, dlen);
    ZSTD_CDict *cd;
    ZSTD_CCtx *cc = ZSTD_createCCtx();
    if (p.hashLog < 18) p.hashLog = 18;
    if (p.strategy != ZSTD_fast && p.chainLog < 18) p.chainLog = 18;
    cd = ZSTD_createCDict_advanced(d, dlen, ZSTD_dlm_byRef, ZSTD_dct_rawContent, p,
                                   ZSTD_defaultCMem);
    ZSTD_CCtx_setParameter(cc, ZSTD_c_compressionLevel, level);
    ZSTD_CCtx_setParameter(cc, ZSTD_c_windowLog, wlog);
    ZSTD_CCtx_setParameter(cc, ZSTD_c_checksumFlag, 1);
    ZSTD_CCtx_setPledgedSrcSize(cc, blen);
    ZSTD_CCtx_setParameter(cc, ZSTD_c_forceAttachDict, pref);
    ZSTD_CCtx_refCDict(cc, cd);
    out = malloc(ZSTD_compressBound(blen));
    n = ZSTD_compress2(cc, out, ZSTD_compressBound(blen), b, blen);
    if (ZSTD_isError(n)) return 1;
    fwrite(out, 1, n, stdout);
    return 0;
}
C
    write_file("$c/body", $mem_body);
    system("cc -o '$c/ref' '$c/ref.c' -lzstd 2>'$c/cc.log'") == 0
        or skip 'the reference program does not build', 4;
    my $loaded = $s->error_log =~ /AH30307: .*, zstd (\d+)\.(\d+)\.(\d+)\)/
                 ? $1 * 10000 + $2 * 100 + $3 : 0;
    my $ref_version = `'$c/ref'` + 0;
    skip "the reference program runs on libzstd $ref_version, mod_zstd on $loaded", 4
        if $ref_version != $loaded;
    # ZSTD_dictDefaultAttach, ZSTD_dictForceAttach, ZSTD_dictForceCopy
    my %ref = map { $_->[0] => scalar `'$c/ref' '$mem_file' '$c/body' $_->[1] $_->[2] 20` }
              (['1 own', 1, 0], ['1 attach', 1, 1], ['1 copy', 1, 2], ['3 own', 3, 0],
               ['3 attach', 3, 1]);
    ok($ref{'1 own'} ne $ref{'1 attach'} && $ref{'1 own'} eq $ref{'1 copy'},
       'level 1: libzstd\'s choice for this body is to copy');
    my ($f1) = dcz_frame_at(1);
    is(length($f1 // ''), length($ref{'1 own'}),
       'level 1, CDict of at most 1.125 MiB: libzstd chooses, and copies (frame size)');
    ok(defined $f1 && $f1 eq $ref{'1 own'}, 'level 1: the same frame as libzstd\'s choice');
    my ($f3) = dcz_frame_at(3);
    ok(defined $f3 && $f3 eq $ref{'3 attach'} && $f3 ne $ref{'3 own'},
       'level 3, CDict above 1.125 MiB: attached, where libzstd would copy');
}

# HEAD gets the Content-Encoding, Vary and ETag of GET, and either GET's
# Content-Length or none, whatever the handler sends for it.
my $big = $dict x 5;
my $cl = <<'CGI';
print "Content-Type: text/html\r\nContent-Length: 50000\r\n\r\n";
exit 0 if $ENV{REQUEST_METHOD} eq 'HEAD';
print "x" x 50000;
CGI
my $proxy_conf = <<"CONF";
ZstdDczDictionary $file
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
my $h = start_httpd(
    modules => ['proxy', 'proxy_http'],
    files => { 'page.html' => $page, 'm/page.html' => $page, 'big.html' => $big,
               'b/page.html' => $page, 'b/big.html' => $big },
    scripts => { 'cl.cgi' => $cl },
    conf => $proxy_conf,
);
my @dcz = ($chrome, "Available-Dictionary: $ad");
for my $c (['/page.html', 'file in one bucket'], ['/m/page.html', 'file in 8000-byte buckets'],
           ['/big.html', '1 MB file'], ['/cl.cgi', 'CGI that sends no body for HEAD'],
           ['/p/page.html', 'mod_proxy_http'], ['/p/big.html', 'mod_proxy_http, 1 MB']) {
    my ($path, $name) = @$c;
    my $g = $h->get($path, headers => \@dcz);
    my $hd = $h->get($path, method => 'HEAD', headers => \@dcz);
    is(coding($g), 'dcz', "$name: GET is dcz");
    is(join(' | ', map { $hd->header($_) // '-' } qw(Content-Encoding Vary ETag)),
       join(' | ', map { $g->header($_) // '-' } qw(Content-Encoding Vary ETag)),
       "$name: HEAD has the Content-Encoding, Vary and ETag of GET");
    my ($hl, $gl) = ($hd->header('Content-Length'), $g->header('Content-Length'));
    ok(!defined $hl || (defined $gl && $hl eq $gl),
       "$name: HEAD has no Content-Length or the one of GET")
        or diag('HEAD ' . $hl . ', GET ' . ($gl // 'none'));
    my $raw = $h->stream_get($path, method => 'HEAD', headers => \@dcz);
    is($raw->{code} . ' ' . length($raw->{raw}), '200 0', "$name: HEAD sends no body");
}
$h->stop;

# A dcz context that cannot be made leaves the response as it is.
SKIP: {
    skip 'no C compiler for the libzstd stand-in', 8 unless system('cc --version >/dev/null 2>&1') == 0;
    my $sd = tempdir('shim-XXXXXXXX', DIR => $tmp, CLEANUP => 1);
    write_file("$sd/shim.c", "#include <stddef.h>\n"
               . "size_t ZSTD_CCtx_refCDict(void *c, const void *d)\n"
               . "{ (void)c; (void)d; return (size_t)-1; }\n");
    system("cc -shared -fPIC -o $sd/shim.so $sd/shim.c") == 0 or die "shim build failed";
    my $f = start_httpd(
        modules => ['proxy', 'proxy_http'],
        env => { LD_PRELOAD => "$sd/shim.so" },
        files => { 'big.html' => $big, 'b/big.html' => $big },
        scripts => { 'x.cgi' => "print \"Content-Type: text/html\\r\\n\\r\\n\";\nprint \"x\" x 50000;\n" },
        conf => $proxy_conf,
    );
    for my $c (['/big.html', $big, 'default handler'], ['/x.cgi', 'x' x 50000, 'CGI'],
               ['/p/big.html', $big, 'mod_proxy_http']) {
        my ($path, $body, $name) = @$c;
        $r = $f->get($path, headers => \@dcz, timeout => 10);
        is($r->{code} . ' ' . $r->{curl} . ' ' . coding($r), '200 0 none',
           "no dcz context, $name: 200, uncompressed") or diag($r->{err});
        ok($r->{body} eq $body, "no dcz context, $name: the whole body");
    }
    like($f->error_log, qr/AH30333: \[CREATE_CTX\] dcz CDict: /, 'no dcz context: the error log says why');
    is(coding($f->get('/big.html', headers => ['Accept-Encoding: zstd'])), 'zstd',
       'no dcz context: a zstd client still gets zstd');
}

done_testing();
