# The libzstd loaded at run time must have the major.minor version the
# module was built with.

use strict;
use warnings;

use Test::More;
use File::Temp qw(tempdir);
use ZstdTest;

plan skip_all => 'no C compiler for the libzstd stand-in'
    unless system('cc --version >/dev/null 2>&1') == 0;

my $built = $ENV{ZT_ZSTD_BUILD_VERSION};
if (!$built) {
    ($built) = `printf '#include <zstd.h>\\nZSTD_VERSION_NUMBER\\n' | cc -E -P - 2>/dev/null` =~ /^(\d+)\s*$/m;
}
die "cannot tell which zstd.h the module was built with\n" unless $built;
my ($major, $minor, $release) = (int($built / 10000), int($built / 100) % 100, $built % 100);

# A stand-in that reports another libzstd version.
my $dir = tempdir('shim-XXXXXXXX', DIR => $ENV{ZT_TMP} || File::Spec->tmpdir, CLEANUP => 1);
sub shim {
    my ($v) = @_;
    my $n = sprintf('%d%02d%02d', @$v);
    my $so = "$dir/v$n.so";
    write_file("$dir/v$n.c", sprintf(<<'C', $n + 0, join('.', @$v)));
unsigned ZSTD_versionNumber(void) { return %d; }
const char *ZSTD_versionString(void) { return "%s"; }
C
    system("cc -shared -fPIC -o $so $dir/v$n.c") == 0 or die "shim build failed";
    return $so;
}

for my $v ([$major, $minor - 1, 9], [$major, $minor + 1, 0], [$major + 1, $minor, $release]) {
    next if $v->[1] < 0;
    my $loaded = join('.', @$v);
    my ($rc, $out) = config_test(env => { LD_PRELOAD => shim($v) });
    isnt($rc, 0, "loaded libzstd $loaded: httpd refuses to start");
    like($out, qr/AH30321: mod_zstd was built with libzstd $major\.$minor\.$release and cannot use the loaded libzstd \Q$loaded\E, rebuild the module/,
         "loaded libzstd $loaded: message");
}

my $version = ZstdTest::module_version();
for my $v ([$major, $minor, 0], [$major, $minor, 99]) {
    my $loaded = join('.', @$v);
    my $s = start_httpd(env => { LD_PRELOAD => shim($v) },
                        files => { 'f.html' => gen_text(5000) },
                        conf => "SetOutputFilter ZSTD_COMPRESS\n");
    like($s->error_log, qr/mod_zstd cl:15, wk:\d+ \(v\Q$version\E, zstd \Q$loaded\E\)/,
         "loaded libzstd $loaded: starts");
    my $r = $s->get('/f.html', headers => ['Accept-Encoding: zstd']);
    is(zstd_decode($r->{body}), gen_text(5000), "loaded libzstd $loaded: compresses");
    $s->stop;
}

done_testing();
