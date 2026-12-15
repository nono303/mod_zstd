# Levels above 19 send level 19's 8 MiB window and use level 19's tables.

use strict;
use warnings;

use Test::More;
use ZstdTest;

my $body = gen_text(100_000, 11);
my %scripts = ('body.cgi' => <<'CGI');
$| = 1;
print "Content-Type: text/html\r\n\r\n";
open(my $f, '<:raw', $ENV{DOCUMENT_ROOT} . '/body.txt') or die;
local $/ = \16384;
print while <$f>;
CGI

for my $level (20, 21, 22) {
    my $s = start_httpd(
        one_child => 1,
        files => { 'body.txt' => $body },
        scripts => \%scripts,
        conf => "SetOutputFilter ZSTD_COMPRESS\nZstdCompressionLevel $level\n",
    );
    my $before;
    if ($level == 22) {
        my @kids = $s->children;
        die "expected one MPM child, found @kids\n" unless @kids == 1;
        ($before) = ZstdTest::read_file("/proc/$kids[0]/status") =~ /^VmHWM:\s+(\d+) kB/m;
    }
    my $r = $s->get('/body.cgi', headers => ['Accept-Encoding: zstd']);
    is(zstd_decode($r->{body}), $body, "level $level: body of unknown length decodes");
    my ($frame) = zstd_frames($r->{body});
    ok(!defined $frame->{content_size}, "level $level: frame of unknown size");
    is($frame->{window}, 8 << 20, "level $level: 8 MiB window");
    if ($level == 22) {
        my @kids = $s->children;
        my ($after) = ZstdTest::read_file("/proc/$kids[0]/status") =~ /^VmHWM:\s+(\d+) kB/m;
        my $grew = ($after - $before) >> 10;
        ok($grew < 300, "level 22: peak memory grew by less than 300 MiB (grew $grew MiB)");
    }
    $s->stop;
}

done_testing();
