# ZstdFirstBlockSize: the first N bytes of a body end a block of their own,
# once per response and only when more body follows, and that block reaches
# the client before the rest is compressed.

use strict;
use warnings;

use Test::More;
use Cwd qw(realpath);
use Digest::SHA qw(sha256_hex);
use File::Temp qw(tempdir);
use MIME::Base64 qw(encode_base64);
use POSIX ();
use Time::HiRes qw(sleep time);
use ZstdTest;

my $cc = system('cc --version >/dev/null 2>&1') == 0;

# The ZSTD_VERSION_NUMBER of the zstd.h the module was built with
my $built = $ENV{ZT_ZSTD_BUILD_VERSION};
if (!$built && $cc) {
    ($built) = `printf '#include <zstd.h>\\nZSTD_VERSION_NUMBER\\n' | cc -E -P - 2>/dev/null` =~ /^(\d+)\s*$/m;
}
die "cannot tell which zstd.h the module was built with\n" if $cc && !$built;

my $tmp = $ENV{ZT_TMP} || File::Spec->tmpdir;
my $dir = realpath(tempdir('fb-XXXXXXXX', DIR => $tmp, CLEANUP => 1));

# blocks FRAME DICT|- END...: feeds FRAME to ZSTD_decompressStream up to each
# byte offset END in turn and prints the decoded size after each.
write_file("$dir/blocks.c", <<'C');
#include <zstd.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
static char *slurp(const char *path, size_t *len) {
    FILE *f = fopen(path, "rb"); char *p;
    if (!f) exit(2);
    fseek(f, 0, SEEK_END); *len = ftell(f); fseek(f, 0, SEEK_SET);
    p = malloc(*len + 1);
    if (fread(p, 1, *len, f) != *len) exit(2);
    fclose(f);
    return p;
}
int main(int argc, char **argv) {
    size_t flen, dlen, prev = 0, total = 0, cap = ZSTD_DStreamOutSize();
    char *frame, *out = malloc(cap);
    ZSTD_DCtx *d = ZSTD_createDCtx();
    int i;
    if (argc < 3) return 2;
    frame = slurp(argv[1], &flen);
    if (strcmp(argv[2], "-") != 0) {
        char *dict = slurp(argv[2], &dlen);
        if (ZSTD_isError(ZSTD_DCtx_loadDictionary(d, dict, dlen))) return 3;
    }
    for (i = 3; i < argc; i++) {
        size_t end = strtoul(argv[i], NULL, 10);
        ZSTD_inBuffer in = { frame + prev, end - prev, 0 };
        if (end < prev || end > flen) return 4;
        for (;;) {
            ZSTD_outBuffer o = { out, cap, 0 };
            size_t r = ZSTD_decompressStream(d, &o, &in);
            if (ZSTD_isError(r)) {
                fprintf(stderr, "%s\n", ZSTD_getErrorName(r));
                return 5;
            }
            total += o.pos;
            if (in.pos == in.size && o.pos < cap) break;
        }
        printf("%zu\n", total);
        prev = end;
    }
    return 0;
}
C
my $decoder = $cc && system("cc -o '$dir/blocks' '$dir/blocks.c' -lzstd 2>'$dir/cc.log'") == 0;
my $nodec = $cc ? 'the block decoder does not build' : 'needs a C compiler for the block decoder';

# The decoded size of $data after each byte offset in @ends, with the
# dictionary file $dict. Empty when it does not decode.
sub decoded {
    my ($data, $dict, @ends) = @_;
    write_file("$dir/frame", $data);
    my @out = `'$dir/blocks' '$dir/frame' '${\($dict // '-')}' @ends 2>/dev/null`;
    return () if $?;
    chomp @out;
    return @out;
}

# The decoded size after each block of the zstd frame $frame.
sub block_sizes {
    my ($frame, $dict) = @_;
    my ($f, @more) = eval { zstd_frames($frame) };
    return () if !$f || @more;
    my $pos = length($frame) - ($f->{checksum} ? 4 : 0);
    $pos -= 3 + $_->{size} for @{$f->{blocks}};
    my @ends = map { $pos += 3 + $_->{size} } @{$f->{blocks}};
    $ends[-1] = length($frame);
    return decoded($frame, $dict, @ends);
}

sub has { my ($n, @sizes) = @_; return scalar grep { $_ == $n } @sizes }

my $text = gen_text(300_000, 28);
my $dict = gen_text(100_000, 29);
my $hex = sha256_hex($dict);
my $dict_file = "$dir/site-$hex.dict";
write_file($dict_file, $dict);
my $magic = "\x5e\x2a\x4d\x18\x20\x00\x00\x00";
my @zstd = ('Accept-Encoding: zstd');
my @dcz = ('Accept-Encoding: zstd, dcz',
           'Available-Dictionary: :' . encode_base64(pack('H*', $hex), '') . ':');

# 1. Configuration
for my $v (qw(0 1 4096 131072)) {
    my ($rc, $out) = config_test(conf => "ZstdFirstBlockSize $v\n");
    is($rc, 0, "ZstdFirstBlockSize $v loads") or diag($out);
}
for my $bad (qw(131073 -1 abc 4k)) {
    my ($rc, $out) = config_test(conf => "ZstdFirstBlockSize $bad\n");
    isnt($rc, 0, "ZstdFirstBlockSize $bad is rejected");
    like($out, qr/ZstdFirstBlockSize must be 0 or between 1 and 131072/, "ZstdFirstBlockSize $bad: message");
}
# httpd itself refuses an empty argument to a directive that takes one.
my ($rc, $out) = config_test(conf => "ZstdFirstBlockSize \"\"\n");
isnt($rc, 0, 'ZstdFirstBlockSize "" is rejected');
like($out, qr/ZstdFirstBlockSize takes one argument/, 'ZstdFirstBlockSize "": httpd\'s message');
($rc, $out) = config_test(conf => "<VirtualHost 127.0.0.1:__PORT__>\n    ZstdFirstBlockSize 4096\n</VirtualHost>\n");
is($rc, 0, 'ZstdFirstBlockSize loads in a virtual host') or diag($out);
($rc, $out) = config_test(conf => "<Directory \"__ROOT__/htdocs\">\n    ZstdFirstBlockSize 4096\n</Directory>\n");
is($rc, 0, 'ZstdFirstBlockSize loads in <Directory>') or diag($out);

my $cat = <<'CGI';
open(my $f, '<:raw', "$ENV{DOCUMENT_ROOT}/off/f.html") or die;
local $/;
my $body = <$f>;
print "Content-Type: text/html\r\n\r\n", $body;
CGI

# 100 bytes, then a pause long enough for the filter to flush them
my $pause = <<'CGI';
$| = 1;
open(my $f, '<:raw', "$ENV{DOCUMENT_ROOT}/off/f.html") or die;
local $/;
my $body = <$f>;
print "Content-Type: text/html\r\n\r\n", substr($body, 0, 100);
select(undef, undef, undef, 1);
print substr($body, 100);
CGI

# t/12's whole.cgi?CL,N: Content-Length CL, then N bytes, all in one write
my $whole = <<'CGI';
my ($cl, $n) = split(/,/, $ENV{QUERY_STRING});
print "Content-Type: text/html\r\nContent-Length: $cl\r\n\r\n" . ('x' x $n);
CGI

my %files;
for my $d (qw(on off)) {
    $files{"$d/f.html"} = $text;
    $files{"$d/pieces/f.html"} = $text;
    $files{"$d/$_.html"} = substr($text, 0, $_) for 4095, 4096, 4097, 100_000;
}
$files{'max/100000.html'} = substr($text, 0, 100_000);
$files{'cblock/f.html'} = $text;
$files{'cbonly/f.html'} = $text;
my $cblock = $built && $built >= 10506 ? 'ZstdTargetCBlockSize 2048' : '';

my $s = start_httpd(
    files => \%files,
    scripts => { 'on/f.cgi' => $cat, 'off/f.cgi' => $cat, 'on/pause.cgi' => $pause,
                 'on/whole.cgi' => $whole, 'off/whole.cgi' => $whole },
    conf => <<"CONF",
SetOutputFilter ZSTD_COMPRESS
SetEnv ap_trust_cgilike_cl 1
ZstdDczDictionary $dict_file
<Directory "__ROOT__/htdocs/on">
    ZstdFirstBlockSize 4096
</Directory>
<Directory "__ROOT__/htdocs/max">
    ZstdFirstBlockSize 131072
</Directory>
<Directory "__ROOT__/htdocs/cblock">
    ZstdFirstBlockSize 4096
    $cblock
</Directory>
<Directory "__ROOT__/htdocs/cbonly">
    $cblock
</Directory>
<DirectoryMatch "/pieces">
    EnableMMap Off
</DirectoryMatch>
CONF
);

sub get { my ($path, @h) = @_; return $s->get($path, headers => [@h ? @h : @zstd]) }

# The error log after offset $from, once it matches $re or after 20 seconds.
sub log_from {
    my ($from, $re) = @_;
    my $deadline = time + 20;
    my $log;
    while (1) {
        $log = substr($s->error_log, $from);
        last if $log =~ $re || time > $deadline;
        sleep(0.05);
    }
    return $log;
}

# 2 and 3. A static file, a CGI response and a dcz response: with 4096 the
# first block ends at 4096, with 0 no block does.
for my $way (['static file', 'f.html', 'zstd'], ['CGI', 'f.cgi', 'zstd'], ['dcz', 'f.html', 'dcz']) {
    my ($name, $file, $coding) = @$way;
    for my $d (qw(on off)) {
        my $r = get("/$d/$file", $coding eq 'dcz' ? @dcz : @zstd);
        my $label = ($d eq 'on' ? 4096 : 0) . ", $name";
        is($r->header('Content-Encoding'), $coding, "$label: $coding");
        my ($frame, $dict_arg) = ($r->{body}, undef);
        if ($coding eq 'dcz') {
            is(substr($frame, 0, 8), $magic, "$label: the dcz header");
            ($frame, $dict_arg) = (substr($frame, 40), $dict_file);
        }
        is(zstd_decode($frame, $dict_arg), $text, "$label: decodes");
        SKIP: {
            skip $nodec, 2 unless $decoder;
            my @sizes = block_sizes($frame, $dict_arg);
            is($sizes[-1], length($text), "$label: decodes block by block");
            if ($d eq 'on') {
                ok(has(4096, @sizes), "$label: a block ends at 4096") or diag("@sizes");
            } else {
                ok(!has(4096, @sizes), "$label: no block ends at 4096") or diag("@sizes");
            }
        }
    }
}

# The flush comes once: a file read in pieces gets exactly one more block
# than with 0.
SKIP: {
    skip $nodec, 2 unless $decoder;
    my @on = block_sizes(get('/on/pieces/f.html')->{body});
    my @off = block_sizes(get('/off/pieces/f.html')->{body});
    ok(has(4096, @on), '4096, file read in pieces: a block ends at 4096') or diag("@on");
    ok(@off && @on == @off + 1, '4096, file read in pieces: one flush (' . @on . ' blocks, ' . @off . ' with 0)')
        or diag("4096: @on\n0: @off");
}

# 4 and 5. A body of 4096 bytes or less, or shorter than the setting, gets
# the same output as with 0.
for my $len (4095, 4096) {
    my $on = get("/on/$len.html")->{body};
    my $off = get("/off/$len.html")->{body};
    is(zstd_decode($on), substr($text, 0, $len), "4096, body of $len bytes: decodes");
    ok($on eq $off, "4096, body of $len bytes: the same output as with 0");
}
my $r = get('/on/4097.html');
is(zstd_decode($r->{body}), substr($text, 0, 4097), '4096, body of 4097 bytes: decodes');
my @sizes;
SKIP: {
    skip $nodec, 1 unless $decoder;
    @sizes = block_sizes($r->{body});
    is("@sizes", '4096 4097', '4096, body of 4097 bytes: blocks end at 4096 and 4097');
}
my $max = get('/max/100000.html')->{body};
is(zstd_decode($max), substr($text, 0, 100_000), '131072, body of 100000 bytes: decodes');
ok($max eq get('/off/100000.html')->{body}, '131072, body of 100000 bytes: the same output as with 0');

# 7. A flush before 4096 bytes, here from a CGI that pauses after 100 bytes,
# leaves the one at 4096.
$r = get('/on/pause.cgi');
is(zstd_decode($r->{body}), $text, '4096, CGI that pauses after 100 bytes: decodes');
SKIP: {
    skip $nodec, 1 unless $decoder;
    @sizes = block_sizes($r->{body});
    ok(has(100, @sizes) && has(4096, @sizes),
       '4096, CGI that pauses after 100 bytes: blocks end at 100 and at 4096') or diag("@sizes");
}

# 8. With ZstdTargetCBlockSize, and that setting alone
SKIP: {
    skip($built ? "built with zstd.h $built, which has no ZstdTargetCBlockSize"
                : 'cannot tell which zstd.h the module was built with', 3) unless $cblock;
    $r = get('/cblock/f.html');
    is(zstd_decode($r->{body}), $text, '4096 and ZstdTargetCBlockSize 2048: decodes');
    skip $nodec, 2 unless $decoder;
    @sizes = block_sizes($r->{body});
    ok(has(4096, @sizes), '4096 and ZstdTargetCBlockSize 2048: a block ends at 4096') or diag("@sizes");
    @sizes = block_sizes(get('/cbonly/f.html')->{body});
    ok(@sizes && !has(4096, @sizes), 'ZstdTargetCBlockSize 2048 alone: no block ends at 4096') or diag("@sizes");
}

# A body that breaks its Content-Length in the bucket that crosses 4096. Too
# long, it fails before anything goes out, as with 0. Too short, it shows
# only at the end of the body, after the first block has gone out.
for my $d (qw(off on)) {
    my $label = ($d eq 'on' ? 4096 : 0) . ', Content-Length 5000 and 9000 bytes';
    my $from = length($s->error_log);
    $r = get("/$d/whole.cgi?5000,9000");
    is($r->{code} . ' ' . $r->{curl}, '502 0', "$label: a complete 502") or diag($r->{err});
    like($r->{body}, qr/Bad Gateway/, "$label: the error page");
    like(log_from($from, qr/AH30317/), qr/AH30317: Response body is longer than its Content-Length of 5000/,
         "$label: error log");
}
my $from = length($s->error_log);
$r = get('/on/whole.cgi?9000,5000');
is($r->{curl}, $s->h2c ? 92 : 18, '4096, Content-Length 9000 and 5000 bytes: the response ends early')
    or diag($r->{err});
like(log_from($from, qr/AH30317/), qr/AH30317: Response body is shorter than its Content-Length of 9000/,
     '4096, Content-Length 9000 and 5000 bytes: error log');
$s->stop;

# A body without Content-Length that reaches the filter in one bucket: a file
# whose Content-Length mod_filter removes. The frame header gives its size
# all the same.
$s = start_httpd(
    files => { 'on/6000.html' => substr($text, 0, 6000), 'off/6000.html' => substr($text, 0, 6000) },
    conf => <<'CONF',
FilterDeclare COMPRESS_ZSTD CONTENT_SET
FilterProvider COMPRESS_ZSTD ZSTD_COMPRESS "%{Content_Type}=~ /.*/"
FilterProtocol COMPRESS_ZSTD ZSTD_COMPRESS change=yes
FilterChain COMPRESS_ZSTD
EnableMMAP On
<Directory "__ROOT__/htdocs/on">
    ZstdFirstBlockSize 4096
</Directory>
CONF
);
my %one;
for my $d (qw(off on)) {
    my $label = ($d eq 'on' ? 4096 : 0) . ', 6000 bytes in one bucket without Content-Length';
    $r = $s->get("/$d/6000.html", headers => \@zstd);
    is(zstd_decode($r->{body}), substr($text, 0, 6000), "$label: decodes");
    ok(!defined $r->header('ETag'), "$label: no ETag, so mod_filter removed Content-Length too");
    my ($f) = eval { zstd_frames($r->{body}) };
    $one{$d} = $f || {};
    is($one{$d}{content_size}, 6000, "$label: the frame header gives its size");
    SKIP: {
        skip $nodec, 1 unless $decoder;
        @sizes = block_sizes($r->{body});
        if ($d eq 'on') {
            ok(has(4096, @sizes), "$label: a block ends at 4096") or diag("@sizes");
        } else {
            ok(@sizes && !has(4096, @sizes), "$label: no block ends at 4096") or diag("@sizes");
        }
    }
}
ok(defined $one{on}{window} && defined $one{off}{window} && $one{on}{window} <= $one{off}{window},
   '4096, 6000 bytes in one bucket without Content-Length: a window no larger than with 0 ('
   . ($one{on}{window} // '-') . ', ' . ($one{off}{window} // '-') . ' with 0)');
$s->stop;

# The threads of all MPM children, once their number holds for 0.2 s.
sub tasks {
    my ($s) = @_;
    my $deadline = time + 20;
    my ($n, $last);
    while (1) {
        my @kids = $s->children;
        die "no MPM child\n" unless @kids;
        $n = 0;
        $n += scalar(my @t = glob("/proc/$_/task/*")) for @kids;
        last if ($last && $n == $last) || time > $deadline;
        $last = $n;
        sleep(0.2);
    }
    return $n;
}

# 9. A CGI response has no Content-Length, so libzstd compresses it with its
# worker threads. With ZstdContextCache 1 the context is kept after the
# response, and the child still holds the threads libzstd started for it.
SKIP: {
    skip 'needs /proc', 3 unless -r "/proc/$$/status";
    $s = start_httpd(
        one_child => 1,
        files => { 'off/f.html' => $text },
        scripts => { 'on/f.cgi' => $cat },
        conf => <<'CONF',
SetOutputFilter ZSTD_COMPRESS
ZstdContextCache 1
<Directory "__ROOT__/htdocs/on">
    ZstdFirstBlockSize 4096
</Directory>
CONF
    );
    my ($wk) = $s->error_log =~ /mod_zstd cl:-?\d+, wk:(\d+)/;
    my $base = tasks($s);
    $r = $s->stream_get('/on/f.cgi', headers => \@zstd);
    my $added = tasks($s) - $base;
    is(zstd_decode($r->{body}), $text, '4096, CGI with ZstdContextCache 1: decodes');
    ok($wk && $added == $wk,
       "4096, CGI: libzstd started its worker threads for the response (the kept context holds $added, wk:"
       . ($wk // '-') . ')');
    skip $nodec, 1 unless $decoder;
    @sizes = block_sizes($r->{body});
    ok(has(4096, @sizes), '4096, CGI on worker threads: a block ends at 4096') or diag("@sizes");
}
$s->stop;

# 6. Scope: a directory, a nested one, virtual hosts, and no .htaccess
$s = start_httpd(
    files => { 'f.html' => $text, 'dir/f.html' => $text, 'dir/off/f.html' => $text,
               'ht/f.html' => $text, 'ht/.htaccess' => "ZstdFirstBlockSize 4096\n" },
    conf => <<'CONF',
SetOutputFilter ZSTD_COMPRESS
ZstdFirstBlockSize 8192
<Directory "__ROOT__/htdocs/dir">
    ZstdFirstBlockSize 4096
</Directory>
<Directory "__ROOT__/htdocs/dir/off">
    ZstdFirstBlockSize 0
</Directory>
<Directory "__ROOT__/htdocs/ht">
    AllowOverride All
</Directory>
<VirtualHost 127.0.0.1:__PORT__>
    ServerName main.test
</VirtualHost>
<VirtualHost 127.0.0.1:__PORT__>
    ServerName own.test
    ZstdFirstBlockSize 16384
</VirtualHost>
<VirtualHost 127.0.0.1:__PORT__>
    ServerName zero.test
    ZstdFirstBlockSize 0
</VirtualHost>
CONF
);
for my $c (['main.test', '/f.html', 8192, 'the main server\'s 8192'],
           ['main.test', '/dir/f.html', 4096, '4096 in <Directory>'],
           ['main.test', '/dir/off/f.html', 0, '0 in a nested <Directory>'],
           ['own.test', '/f.html', 16384, 'its own 16384'],
           ['own.test', '/dir/f.html', 4096, '4096 in <Directory>'],
           ['own.test', '/dir/off/f.html', 0, '0 in a nested <Directory>'],
           ['zero.test', '/f.html', 0, 'its own 0']) {
    my ($host, $path, $n, $why) = @$c;
    SKIP: {
        skip $nodec, 2 unless $decoder;
        $r = $s->get($path, headers => ["Host: $host", @zstd]);
        @sizes = block_sizes($r->{body});
        is($sizes[-1], length($text), "$host$path: decodes block by block");
        my @wrong = grep { $_ != $n && has($_, @sizes) } 4096, 8192, 16384;
        ok(($n == 0 || has($n, @sizes)) && !@wrong,
           "$host$path: $why" . ($n ? ", a block ends at $n" : ', no early block')) or diag("@sizes");
    }
}
$r = $s->get('/ht/f.html', headers => \@zstd);
is($r->{code}, 500, '.htaccess: 500');
like($s->error_log_until(qr/ZstdFirstBlockSize not allowed here/), qr/ZstdFirstBlockSize not allowed here/,
     '.htaccess: ZstdFirstBlockSize not allowed here');
$s->stop;

# 10. The first block reaches the client while the rest is compressed. 6 MB
# of lines drawn from 300 take seconds at level 19 and compress to less
# than mod_zstd's output buffer, so with 0 nothing goes out before the end.
# Where either response decodes but takes a second or less, the body
# doubles, up to 4 times.

# Seconds from the request until the client could decode 4096 bytes, and
# until the response ended. A response that is all there at once comes with
# a Content-Length rather than chunked.
sub head_and_end {
    my ($r) = @_;
    my $chunked = grep { /chunked/i } @{$r->{headers}{'transfer-encoding'} || []};
    my $head;
    for my $a (@{$r->{arrivals}}) {
        my $body = $chunked ? $r->body_at($a->[0]) : substr($r->{raw}, 0, $a->[1]);
        my ($n) = decoded($body, undef, length($body));
        if (($n // 0) >= 4096) {
            $head = $a->[0];
            last;
        }
    }
    my $end = @{$r->{arrivals}} ? $r->{arrivals}[-1][0] : undef;
    return map { defined $_ ? sprintf('%.2f', $_) : 'never' } $head, $end;
}

# GET $path over h2c with curl, which writes the body out as it arrives.
# Returns the fields of stream_get that head_and_end reads, body and
# complete.
sub h2c_stream {
    my ($path) = @_;
    my $t0 = time;
    my $pid = open(my $fh, '-|') // die "fork: $!";
    if ($pid == 0) {
        exec('curl', '-sS', '-N', '--http2-prior-knowledge', '--max-time', '60',
             '-H', $zstd[0], '-o', '-', $s->url($path)) or POSIX::_exit(127);
    }
    binmode($fh);
    my ($buf, @arrivals) = ('');
    while (sysread($fh, my $chunk, 65536)) {
        $buf .= $chunk;
        push @arrivals, [time - $t0, length $buf];
    }
    close($fh);
    return { raw => $buf, body => $buf, arrivals => \@arrivals, headers => {}, complete => $? == 0 };
}

my @lines = map { substr(gen_text(800, 100 + $_), 0, 399) . "\n" } 1 .. 300;
my ($x, $big, $try, %t) = (7, '', 0);
for ($try = 0; ; $try++) {
    while (length($big) < 6_000_000 * 2 ** $try) {
        $x = ($x * 1103515245 + 12345) % 2147483648;
        $big .= $lines[($x >> 16) % @lines];
    }
    $s = start_httpd(
        files => { 'on/big.html' => $big, 'off/big.html' => $big },
        conf => <<'CONF',
SetOutputFilter ZSTD_COMPRESS
ZstdCompressionLevel 19
<Directory "__ROOT__/htdocs/on">
    ZstdFirstBlockSize 4096
</Directory>
CONF
    );
    for my $d (qw(off on)) {
        $r = $s->stream_get("/$d/big.html", headers => \@zstd);
        $t{$d} = [head_and_end($r), $r->{complete} && (zstd_decode($r->{body}) // '') eq $big];
    }
    last if $try == 4 || !grep { $t{$_}[2] && $t{$_}[1] <= 1 } qw(off on);
    $s->stop;
}
my $mb = sprintf('%.0f MB', length($big) / 1_000_000);
my $why = $try == 4 ? "still a second or less with the body doubled 4 times, to $mb"
                    : 'the response did not decode, so the body did not double';
my ($head0, $end0) = @{$t{off}};
my ($head, $end) = @{$t{on}};
ok($t{off}[2], "level 19, 0: $mb body decodes");
ok($t{on}[2], "level 19, 4096: $mb body decodes");
ok($end0 ne 'never' && $end0 > 1, "level 19, 0: compressing the body takes over a second ($end0 s)")
    or diag($why);
ok($end ne 'never' && $end > 1, "level 19, 4096: the response takes over a second ($end s)")
    or diag($why);
SKIP: {
    skip $nodec, 2 unless $decoder;
    ok($head0 ne 'never' && $head0 >= 0.75 * $end0,
       "level 19, 0: the first 4096 bytes arrive with the end ($head0 s of $end0 s)")
        or $try && diag("with 0 nothing leaves early only while the compressed body fits the output buffer, as the 6 MB body does; this run used $mb");
    ok($head ne 'never' && $head < 0.25 * $end,
       "level 19, 4096: the first 4096 bytes arrive long before the end ($head s of $end s)");
}

# The same over h2c
SKIP: {
    skip 'h2c only (ZT_H2C)', 4 unless $s->h2c;
    for my $d (qw(off on)) {
        $r = h2c_stream("/$d/big.html");
        ok($r->{complete} && (zstd_decode($r->{body}) // '') eq $big,
           'level 19, ' . ($d eq 'on' ? 4096 : 0) . ", h2c: $mb body decodes");
        $t{"$d-h2c"} = [head_and_end($r)];
    }
    skip $nodec, 2 unless $decoder;
    ($head0, $end0) = @{$t{'off-h2c'}};
    ($head, $end) = @{$t{'on-h2c'}};
    ok($head0 ne 'never' && $end0 ne 'never' && $head0 >= 0.75 * $end0,
       "level 19, 0, h2c: the first 4096 bytes arrive with the end ($head0 s of $end0 s)")
        or $try && diag("with 0 nothing leaves early only while the compressed body fits the output buffer, as the 6 MB body does; this run used $mb");
    ok($head ne 'never' && $end ne 'never' && $head < 0.25 * $end,
       "level 19, 4096, h2c: the first 4096 bytes arrive long before the end ($head s of $end s)");
}
$s->stop;

done_testing();
