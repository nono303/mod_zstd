# Memory for a response must not grow with its size.

use strict;
use warnings;

use Test::More;
use ZstdTest;

plan skip_all => 'needs /proc' unless -r "/proc/$$/status";

my $s = start_httpd(
    one_child => 1,
    conf => <<'CONF',
SetOutputFilter ZSTD_COMPRESS
ZstdCompressionLevel 1
EnableMMAP Off
CONF
);

sub random_file {
    my ($path, $size) = @_;
    open(my $in, '<:raw', '/dev/urandom') or die;
    open(my $out, '>:raw', $path) or die;
    my $left = $size;
    while ($left > 0) {
        my $n = read($in, my $buf, $left > 1 << 20 ? 1 << 20 : $left);
        print $out $buf;
        $left -= $n;
    }
    close($out) or die;
}

sub hwm_kb {
    my (@kids) = $s->children;
    die "expected one MPM child, found @kids\n" unless @kids == 1;
    my ($kb) = ZstdTest::read_file("/proc/$kids[0]/status") =~ /^VmHWM:\s+(\d+) kB/m;
    return $kb;
}

random_file($s->root . '/htdocs/64m.bin', 64 << 20);
random_file($s->root . '/htdocs/192m.bin', 192 << 20);

my $r = $s->get('/64m.bin', headers => ['Accept-Encoding: zstd'], timeout => 120);
is($r->header('Content-Encoding'), 'zstd', '64 MiB warm-up: zstd');
my $before = hwm_kb();

$r = $s->get('/192m.bin', headers => ['Accept-Encoding: zstd'], timeout => 300);
is($r->header('Content-Encoding'), 'zstd', '192 MiB: zstd');
is(length(zstd_decode($r->{body}) // ''), 192 << 20, '192 MiB: decodes in full');
my $grew = (hwm_kb() - $before) >> 10;
ok($grew < 64, "192 MiB after 64 MiB: peak memory grew by less than 64 MiB (grew $grew MiB)");

done_testing();
