# ZstdTargetCBlockSize: smaller compressed blocks, bounds from the loaded
# libzstd, and a clear error when libzstd cannot do it.
#
# ZT_ZSTD_BUILD_VERSION is the ZSTD_VERSION_NUMBER of the zstd.h the module
# was built with (default: the one the C compiler finds).

use strict;
use warnings;

use Test::More;
use File::Temp qw(tempdir);
use ZstdTest;

my $built = $ENV{ZT_ZSTD_BUILD_VERSION};
if (!$built) {
    ($built) = `printf '#include <zstd.h>\\nZSTD_VERSION_NUMBER\\n' | cc -E -P - 2>/dev/null` =~ /^(\d+)\s*$/m;
}
die "cannot tell which zstd.h the module was built with\n" unless $built;

my $body = gen_text(300_000, 12);

sub largest_block {
    my ($data) = @_;
    my ($frame) = zstd_frames($data);
    my $max = 0;
    for my $b (@{$frame->{blocks}}) {
        $max = $b->{size} if $b->{size} > $max;
    }
    return $max;
}

if ($built < 10506) {
    my ($rc, $out) = config_test(conf => "ZstdTargetCBlockSize 4096\n");
    isnt($rc, 0, "built with zstd.h $built: ZstdTargetCBlockSize 4096 is rejected");
    like($out, qr/ZstdTargetCBlockSize needs libzstd 1\.5\.6 or newer, mod_zstd was built with libzstd 1\.\d+\.\d+/,
         "built with zstd.h $built: message");
    ($rc, $out) = config_test(conf => "ZstdTargetCBlockSize 0\n");
    is($rc, 0, "built with zstd.h $built: ZstdTargetCBlockSize 0 is accepted") or diag($out);
    done_testing();
    exit 0;
}

my $s = start_httpd(
    files => { 'f.html' => $body, 'off/f.html' => $body },
    conf => <<'CONF',
SetOutputFilter ZSTD_COMPRESS
ZstdTargetCBlockSize 4096
<Location /off/>
    ZstdTargetCBlockSize 0
</Location>
CONF
);

my $r = $s->get('/f.html', headers => ['Accept-Encoding: zstd']);
is(zstd_decode($r->{body}), $body, '4096: body decodes');
my $max = largest_block($r->{body});
ok($max <= 6144, "4096: largest compressed block is at most 6 KiB (got $max)");

$r = $s->get('/off/f.html', headers => ['Accept-Encoding: zstd']);
is(zstd_decode($r->{body}), $body, '0 in a Location: body decodes');
$max = largest_block($r->{body});
ok($max > 16384, "0 in a Location: largest compressed block is over 16 KiB (got $max)");
$s->stop;

for my $bad ('100', '200000', 'abc', '-1') {
    my ($rc, $out) = config_test(conf => "ZstdTargetCBlockSize $bad\n");
    isnt($rc, 0, "ZstdTargetCBlockSize $bad is rejected");
    like($out, qr/ZstdTargetCBlockSize must be 0 or between \d+ and \d+/,
         "ZstdTargetCBlockSize $bad: message");
}

SKIP: {
    skip 'no C compiler for the libzstd stand-in', 5 unless system('cc --version >/dev/null 2>&1') == 0;
    # A stand-in for a libzstd of the built major.minor that does not know
    # ZSTD_c_targetCBlockSize (130), as 1.5.5 and older do not.
    my $v = sprintf('%d.%d.0', int($built / 10000), int($built / 100) % 100);
    my $dir = tempdir('shim-XXXXXXXX', DIR => $ENV{ZT_TMP} || File::Spec->tmpdir, CLEANUP => 1);
    write_file("$dir/shim.c", sprintf(<<'C', $v, int($built / 100) * 100));
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stddef.h>
typedef struct { size_t error; int lowerBound; int upperBound; } bounds_t;
bounds_t ZSTD_cParam_getBounds(int param) {
    bounds_t (*real)(int) = (bounds_t (*)(int)) dlsym(RTLD_NEXT, "ZSTD_cParam_getBounds");
    bounds_t unsupported = { (size_t) -40, 0, 0 };
    return param == 130 ? unsupported : real(param);
}
const char *ZSTD_versionString(void) { return "%s"; }
unsigned ZSTD_versionNumber(void) { return %d; }
C
    system("cc -shared -fPIC -o $dir/shim.so $dir/shim.c -ldl") == 0 or die "shim build failed";
    my ($rc, $out) = config_test(conf => "ZstdTargetCBlockSize 4096\n",
                                 env => { LD_PRELOAD => "$dir/shim.so" });
    isnt($rc, 0, 'loaded libzstd without the parameter: rejected');
    like($out, qr/The loaded libzstd \Q$v\E does not support ZstdTargetCBlockSize/,
         'loaded libzstd without the parameter: message');
    ($rc, $out) = config_test(conf => "ZstdTargetCBlockSize 0\n",
                              env => { LD_PRELOAD => "$dir/shim.so" });
    is($rc, 0, 'loaded libzstd without the parameter: 0 is accepted') or diag($out);
    $s = start_httpd(files => { 'f.html' => $body },
                     conf => "SetOutputFilter ZSTD_COMPRESS\nZstdTargetCBlockSize 0\n",
                     env => { LD_PRELOAD => "$dir/shim.so" });
    $r = $s->get('/f.html', headers => ['Accept-Encoding: zstd']);
    is($r->header('Content-Encoding'), 'zstd', 'loaded libzstd without the parameter, 0: zstd');
    is(zstd_decode($r->{body}), $body, 'loaded libzstd without the parameter, 0: body decodes');
}

done_testing();
