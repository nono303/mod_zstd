# ZstdFilterNote: the input, output and ratio notes, and the debug line.

use strict;
use warnings;

use Test::More;
use ZstdTest;

my $text = gen_text(50_000);

my $s = start_httpd(
    files => { 'f.html' => $text, 'empty.html' => '' },
    loglevel => 'info zstd:debug',
    conf => <<'CONF',
SetOutputFilter ZSTD_COMPRESS
ZstdCompressionLevel 1
ZstdFilterNote Input zstd_in
ZstdFilterNote Output zstd_out
ZstdFilterNote Ratio zstd_ratio
CONF
);

my $proto = $s->protocol;
my $r = $s->get('/f.html', headers => ['Accept-Encoding: zstd']);
is(zstd_decode($r->{body}), $text, 'compressed response decodes');
my @log = $s->access_log(1);
my $out = length($r->{body});
my $ratio = int($out * 100 / length($text));
is($log[0], "GET /f.html $proto|200|" . length($text) . "|$out|$ratio",
   'notes: input bytes, output bytes and output as a percentage of input');

$r = $s->get('/f.html');
@log = $s->access_log(2);
is($log[1], "GET /f.html $proto|200|-|-|-", 'identity response sets no notes');

# A body past 4 GiB: the counters and the debug line must not wrap.
my $size = 4 * 1024 ** 3 + 512 * 1024 ** 2;
open(my $fh, '>', $s->root . '/htdocs/big.bin') or die;
truncate($fh, $size) or die "truncate: $!";
close($fh);
$r = $s->get('/big.bin', headers => ['Accept-Encoding: zstd'], timeout => 300);
is($r->header('Content-Encoding'), 'zstd', 'sparse 4.5 GiB file: zstd');
my $frames_ok = eval { my @f = zstd_frames($r->{body}); scalar @f };
is($frames_ok, 1, 'sparse 4.5 GiB file: one complete frame');
@log = $s->access_log(3);
like($log[2], qr/^GET \/big\.bin \Q$proto\E\|200\|$size\|\d+\|0$/, 'sparse 4.5 GiB file: input note');
like($s->error_log, qr/GET \/big\.bin \Q$proto\E \[c:1 w:\d+\] zstd_in:$size zstd_out:\d+ zstd_ratio:0/,
     'debug line prints the input byte count past 4 GiB');
unlink($s->root . '/htdocs/big.bin');

$s->stop;

# A second log takes only requests that have the ratio note, so a note of
# "-" shows apart from no note.
$s = start_httpd(
    files => { 'f.html' => $text, 'empty.html' => '' },
    conf => "SetOutputFilter ZSTD_COMPRESS\nZstdFilterNote zstd_ratio\n"
          . "CustomLog __ROOT__/logs/noted_log \"%r|%{zstd_ratio}n\" \"expr=-n note('zstd_ratio')\"\n",
);
sub noted {
    my ($n) = @_;
    my $path = $s->root . '/logs/noted_log';
    my $deadline = time + 10;
    my @lines;
    while (1) {
        @lines = -e $path ? split(/\n/, read_file($path)) : ();
        last if @lines >= $n || time > $deadline;
        select(undef, undef, undef, 0.05);
    }
    return @lines;
}
$r = $s->get('/f.html', headers => ['Accept-Encoding: zstd']);
@log = $s->access_log(1);
$ratio = int(length($r->{body}) * 100 / length($text));
is($log[0], "GET /f.html $proto|200|-|-|$ratio", 'one argument names the ratio note');

$r = $s->get('/f.html');
$r = $s->get('/empty.html', headers => ['Accept-Encoding: zstd']);
is(zstd_decode($r->{body}), '', 'empty body decodes');
@log = $s->access_log(3);
is($log[2], "GET /empty.html $proto|200|-|-|-", 'empty body: the log shows - for the ratio');
is(join(' ', noted(2)), "GET /f.html $proto|$ratio GET /empty.html $proto|-",
   'empty body: the ratio note is set to -, and an identity response sets none');

done_testing();
