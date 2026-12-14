# dcz: a dictionary file, its copies and its CDicts kept across graceful
# and SIGHUP restarts while the file and the level stay the same, and freed
# once no configuration uses them.

use strict;
use warnings;

use Test::More;
use Cwd qw(realpath);
use Digest::MD5 qw(md5_hex);
use Digest::SHA qw(sha256_hex);
use File::Basename qw(basename);
use File::Temp qw(tempdir);
use MIME::Base64 qw(encode_base64);
use ZstdTest;

plan skip_all => 'needs /proc' unless -r "/proc/$$/status";

my $tmp = $ENV{ZT_TMP} || File::Spec->tmpdir;
my $dir = realpath(tempdir('dczr-XXXXXXXX', DIR => $tmp, CLEANUP => 1));
my $mtime = 1735689600;

sub dictionary {
    my ($name, $data) = @_;
    my $hex = sha256_hex($data);
    my $file = "$dir/$name-$hex.dict";
    write_file($file, $data);
    utime($mtime, $mtime, $file) or die "utime: $!";
    return ($file, $hex);
}

# Point current.dict at a file the way ln -sfn does.
sub point {
    my ($file) = @_;
    unlink("$dir/next.dict");
    symlink(basename($file), "$dir/next.dict") or die "symlink: $!";
    rename("$dir/next.dict", "$dir/current.dict") or die "rename: $!";
}

# Write new bytes of the same length over a file and give it its mtime
# back. True when the inode, the size and the mtime are as before.
sub rewrite {
    my ($file, $data) = @_;
    my @before = stat($file);
    open(my $fh, '+<:raw', $file) or die "open $file: $!";
    print $fh $data;
    close($fh) or die "close $file: $!";
    utime($before[8], $before[9], $file) or die "utime: $!";
    my @after = stat($file);
    return $before[1] == $after[1] && $before[7] == $after[7]
           && $before[9] == $after[9];
}

sub notices {
    my ($log) = @_;
    return $log =~ /(ZstdDczDictionary '[^']*': .*)$/mg;
}

sub rss_kb {
    my ($pid) = @_;
    return read_file("/proc/$pid/status") =~ /^VmRSS:\s+(\d+)/m ? $1 : -1;
}

my $one = gen_text(200_000, 81);
my ($one_file, $one_hex) = dictionary('one', $one);
write_file("$one_file.br", "br copy of one\n");
my $two = gen_text(200_000, 82);
my ($two_file, $two_hex) = dictionary('two', $two);
point($one_file);

my $page = substr($one, 50_000, 20_000) . substr($two, 50_000, 20_000)
         . gen_text(5_000, 83);

sub conf {
    my (%o) = @_;
    return ($o{dict} // "ZstdDczDictionary $dir/current.dict\n")
         . "AddOutputFilterByType ZSTD_COMPRESS text/html\n"
         . ($o{more} // '');
}

# A dcz request with the dictionary whose hash is $hex. Returns the page
# decoded with $file, or what went wrong.
sub dcz {
    my ($srv, $file, $hex, @headers) = @_;
    my $ad = ':' . encode_base64(pack('H*', $hex), '') . ':';
    my $r = $srv->get('/page.html', headers => ['Accept-Encoding: zstd, dcz',
                                                 "Available-Dictionary: $ad", @headers]);
    my $ce = $r->header('Content-Encoding') // 'none';
    return "Content-Encoding $ce" if $ce ne 'dcz';
    return 'bad dcz header'
        if substr($r->{body}, 0, 40) ne "\x5e\x2a\x4d\x18\x20\x00\x00\x00" . pack('H*', $hex);
    return zstd_decode(substr($r->{body}, 40), $file) // "does not decode: $@";
}

# The dictionary URI for identity, zstd and br clients: coding, MD5 of
# the body and ETag of each.
sub served {
    my ($srv) = @_;
    return join(' ', map {
        my $r = $srv->get('/zstd-dcz-dictionary', headers => ["Accept-Encoding: $_"]);
        ($r->header('Content-Encoding') // 'none') . ':' . md5_hex($r->{body}) . ':'
        . ($r->header('ETag') // '-')
    } qw(identity zstd br));
}

my $s = start_httpd(files => { 'page.html' => $page }, conf => conf());
my $log = $s->error_log_until(qr/resuming normal operations/);
my @n = notices($log);
is(scalar(@n), 1, 'startup logs the file once');
like($n[0] // '', qr/^ZstdDczDictionary '\Q$one_file\E': 200000 bytes, SHA-256 $one_hex, 1 CDicts of \d+ bytes in total, br copy '\Q$one_file\E\.br' of 15 bytes$/,
     'at startup the notice has no kept part');
is(dcz($s, $one_file, $one_hex), $page, 'dcz before any restart');
my $before = served($s);

for my $sig (qw(USR1 HUP)) {
    my $name = $sig eq 'USR1' ? 'graceful restart' : 'SIGHUP restart';
    $log = $s->restart($sig);
    @n = notices($log);
    is(scalar(@n), 1, "$name: the notice comes once");
    like($n[0] // '', qr/^ZstdDczDictionary '\Q$one_file\E': 200000 bytes, SHA-256 $one_hex, 1 CDicts of \d+ bytes in total, br copy '\Q$one_file\E\.br' of 15 bytes; kept from the previous load: the file and 1 of 1 CDicts$/,
         "$name with the file and the level unchanged: the file and its CDict are kept");
    unlike($log, qr/Freed /, "$name: nothing is freed");
    is(served($s), $before,
       "$name: the file, its zstd copy and its br copy are served as before");
    is(dcz($s, $one_file, $one_hex), $page, "$name: dcz with the kept CDict decodes");
}

# The same name with new content and a new hash name.
point($two_file);
$log = $s->restart('USR1');
@n = notices($log);
like($n[0] // '', qr/^ZstdDczDictionary '\Q$two_file\E': 200000 bytes, SHA-256 $two_hex, 1 CDicts of \d+ bytes in total$/,
     'current.dict pointed at another file: that file is read, nothing is kept');
like($log, qr/Freed ZstdDczDictionary '\Q$one_file\E' as this load does not use it, with 1 CDicts of \d+ bytes in total/,
     'current.dict pointed at another file: the old file and its CDict are freed');
is(sha256_hex($s->get('/zstd-dcz-dictionary')->{body}), $two_hex,
   'current.dict pointed at another file: the new file is served');
is(dcz($s, $two_file, $two_hex), $page,
   'current.dict pointed at another file: dcz decodes with the new file');
is(dcz($s, $one_file, $one_hex), 'Content-Encoding zstd',
   'current.dict pointed at another file: the old hash gets zstd');

# The same name rewritten in place: only the ctime and the bytes change.
my $two_b = gen_text(200_000, 84);
ok(rewrite($two_file, $two_b), 'premise: the rewrite keeps the inode, the size and the mtime');
$log = $s->restart('USR1');
@n = notices($log);
like($n[0] // '', qr/^ZstdDczDictionary '\Q$two_file\E': 200000 bytes, SHA-256 $two_hex, 1 CDicts of \d+ bytes in total$/,
     'the file rewritten in place: it is read again, nothing is kept');
like($log, qr/Freed ZstdDczDictionary '\Q$two_file\E' as this load does not use it/,
     'the file rewritten in place: what the earlier load kept is freed');
is(sha256_hex($s->get('/zstd-dcz-dictionary')->{body}), sha256_hex($two_b),
   'the file rewritten in place: the new bytes are served');
is(dcz($s, $two_file, $two_hex), $page, 'the file rewritten in place: dcz decodes with the new bytes');

# The .br counts as part of the file.
write_file("$two_file.br", "br copy of two\n");
utime($mtime, $mtime, "$two_file.br") or die "utime: $!";
$log = $s->restart('USR1');
@n = notices($log);
like($n[0] // '', qr/: 200000 bytes, SHA-256 $two_hex, 1 CDicts of \d+ bytes in total, br copy '\Q$two_file\E\.br' of 15 bytes$/,
     'a new .br: the file is read again, nothing is kept');
is($s->get('/zstd-dcz-dictionary', headers => ['Accept-Encoding: br'])->{body}, "br copy of two\n",
   'a new .br: it is served');
ok(rewrite("$two_file.br", "BR COPY OF TWO\n"), 'premise: the .br rewrite keeps the inode, the size and the mtime');
$log = $s->restart('USR1');
@n = notices($log);
like($n[0] // '', qr/: 200000 bytes, SHA-256 $two_hex, 1 CDicts of \d+ bytes in total, br copy '\Q$two_file\E\.br' of 15 bytes$/,
     'the .br rewritten in place: the file is read again, nothing is kept');
is($s->get('/zstd-dcz-dictionary', headers => ['Accept-Encoding: br'])->{body}, "BR COPY OF TWO\n",
   'the .br rewritten in place: the new bytes are served');
unlink("$two_file.br") or die "unlink: $!";
$log = $s->restart('USR1');
@n = notices($log);
like($n[0] // '', qr/: 200000 bytes, SHA-256 $two_hex, 1 CDicts of \d+ bytes in total$/,
     'the .br removed: the file is read again, nothing is kept');
is(sha256_hex($s->get('/zstd-dcz-dictionary', headers => ['Accept-Encoding: br'])->{body}),
   sha256_hex($two_b), 'the .br removed: br clients get the file');

# Levels: one CDict for each, kept while some server uses its level.
my $v3 = "<VirtualHost 127.0.0.1:__PORT__>\n    ServerName three.test\n"
       . "    ZstdCompressionLevel 3\n</VirtualHost>\n";
$log = $s->restart('USR1', conf => conf(more => "ZstdCompressionLevel 19\n"));
@n = notices($log);
like($n[0] // '', qr/, 1 CDicts of \d+ bytes in total; kept from the previous load: the file and 0 of 1 CDicts$/,
     'level 15 to 19: the file is kept and a new CDict is built');
like($log, qr/Freed the level 15 CDict of \d+ bytes of ZstdDczDictionary '\Q$two_file\E'/,
     'level 15 to 19: the level 15 CDict is freed');
is(dcz($s, $two_file, $two_hex), $page, 'level 19: dcz decodes');
$log = $s->restart('USR1', conf => conf(more => "ZstdCompressionLevel 19\n$v3"));
@n = notices($log);
like($n[0] // '', qr/, 2 CDicts of \d+ bytes in total; kept from the previous load: the file and 1 of 2 CDicts$/,
     'a virtual host at level 3 added: the level 19 CDict is kept and a level 3 one built');
unlike($log, qr/Freed /, 'a virtual host at level 3 added: nothing is freed');
is(dcz($s, $two_file, $two_hex, 'Host: three.test'), $page, 'the level 3 virtual host: dcz decodes');
$log = $s->restart('USR1', conf => conf(more => "ZstdCompressionLevel 3\n"));
@n = notices($log);
like($n[0] // '', qr/, 1 CDicts of \d+ bytes in total; kept from the previous load: the file and 1 of 1 CDicts$/,
     'only level 3 left: its CDict is kept');
like($log, qr/Freed the level 19 CDict of \d+ bytes of ZstdDczDictionary '\Q$two_file\E'/,
     'only level 3 left: the level 19 CDict is freed');

# A dropped dictionary.
$log = $s->restart('USR1', conf => conf(dict => ''));
is(scalar(() = notices($log)), 0, 'no dictionary configured: no notice');
like($log, qr/Freed ZstdDczDictionary '\Q$two_file\E' as this load does not use it, with 1 CDicts of \d+ bytes in total/,
     'no dictionary configured: the file and its CDict are freed');
is($s->get('/zstd-dcz-dictionary')->{code}, 404, 'no dictionary configured: the URI is not served');
$log = $s->restart('USR1', conf => conf());
@n = notices($log);
like($n[0] // '', qr/^ZstdDczDictionary '\Q$two_file\E': 200000 bytes, SHA-256 $two_hex, 1 CDicts of \d+ bytes in total$/,
     'configured again: the file is read again, nothing is kept');
is(dcz($s, $two_file, $two_hex), $page, 'configured again: dcz decodes');

# ZstdDcz Off in the only server that names the file.
$log = $s->restart('USR1', conf => conf(more => "ZstdDcz Off\n"));
is(scalar(() = notices($log)), 0, 'ZstdDcz Off: no notice');
like($log, qr/Freed ZstdDczDictionary '\Q$two_file\E' as this load does not use it, with 1 CDicts of \d+ bytes in total/,
     'ZstdDcz Off: the file and its CDict are freed');
$log = $s->restart('USR1', conf => conf());
@n = notices($log);
like($n[0] // '', qr/^ZstdDczDictionary '\Q$two_file\E': 200000 bytes, SHA-256 $two_hex, 1 CDicts of \d+ bytes in total$/,
     'ZstdDcz On again: the file is read again, nothing is kept');
is(dcz($s, $two_file, $two_hex), $page, 'ZstdDcz On again: dcz decodes');
$s->stop;

# A file replaced after its directive checked it: the next restart compares
# the file with the one that was read.
SKIP: {
    my $load = rename_module();
    skip 'no apxs for the module that swaps the file', 5 unless $load;
    my ($swap_file, $swap_hex) = dictionary('swap', gen_text(200_000, 86));
    my $new = gen_text(200_000, 87);
    write_file("$dir/swap-new", $new);
    my $w = start_httpd(files => { 'page.html' => $page }, conf => conf(dict => ''));
    $w->error_log_until(qr/resuming normal operations/);
    $w->restart('USR1', conf => $load . conf(dict => "ZstdDczDictionary $swap_file\n"
                                                     . "ZtRename $dir/swap-new $swap_file\n"));
    is(sha256_hex($w->get('/zstd-dcz-dictionary')->{body}), sha256_hex($new),
       'a file replaced after its check: the bytes read are served');
    $log = $w->restart('USR1', conf => conf(dict => "ZstdDczDictionary $swap_file\n"));
    @n = notices($log);
    like($n[0] // '', qr/^ZstdDczDictionary '\Q$swap_file\E': 200000 bytes, SHA-256 $swap_hex, 1 CDicts of \d+ bytes in total; kept from the previous load: the file and 1 of 1 CDicts$/,
         'a file replaced after its check: the next restart keeps what was read');
    unlike($log, qr/Freed /, 'a file replaced after its check: the next restart frees nothing');
    is(sha256_hex($w->get('/zstd-dcz-dictionary')->{body}), sha256_hex($new),
       'a file replaced after its check: after the next restart the same bytes are served');
    is(dcz($w, $swap_file, $swap_hex), $page,
       'a file replaced after its check: dcz decodes with the file');
    $w->stop;
}

# Freed memory leaves the parent: a 2 MiB file at level 19 has a CDict of
# about 50 MB.
my $big = gen_text(2 * 1024 * 1024, 85);
my ($big_file, $big_hex) = dictionary('big', $big);
my $b = start_httpd(conf => "ZstdDczDictionary $big_file\nZstdCompressionLevel 19\n");
my ($line) = notices($b->error_log_until(qr/resuming normal operations/));
my $cdict_kb = ($line // '') =~ /, 1 CDicts of (\d+) bytes/ ? $1 / 1024 : 0;
ok($cdict_kb > 40_000, 'premise: the level 19 CDict of the 2 MiB file is over 40 MB');
my $rss19 = rss_kb($b->pid);
$b->restart('USR1', conf => "ZstdDczDictionary $big_file\nZstdCompressionLevel 1\n");
my $rss1 = rss_kb($b->pid);
cmp_ok($rss19 - $rss1, '>', 0.8 * $cdict_kb,
       "level 19 to 1: the parent's RSS falls by most of the level 19 CDict ($rss19 to $rss1 kB)");
$b->restart('USR1', conf => "ZstdDczDictionary $big_file\nZstdCompressionLevel 19\n");
$rss19 = rss_kb($b->pid);
$b->restart('USR1', conf => "ZstdCompressionLevel 19\n");
my $rss0 = rss_kb($b->pid);
cmp_ok($rss19 - $rss0, '>', 0.8 * $cdict_kb,
       "the dictionary dropped: the parent's RSS falls by most of its CDict ($rss19 to $rss0 kB)");
$b->stop;

# A CDict from another libzstd is not reused, as after a libzstd upgrade
# and a graceful restart. A stand-in reports the version from a file.
SKIP: {
    skip 'no C compiler for the libzstd stand-in', 4
        unless system('cc --version >/dev/null 2>&1') == 0;
    my $built = $ENV{ZT_ZSTD_BUILD_VERSION};
    if (!$built) {
        ($built) = `printf '#include <zstd.h>\\nZSTD_VERSION_NUMBER\\n' | cc -E -P - 2>/dev/null` =~ /^(\d+)\s*$/m;
    }
    die "cannot tell which zstd.h the module was built with\n" unless $built;
    my $other = $built - $built % 100 + ($built % 100 == 99 ? 98 : 99);
    my $shim = tempdir('shim-XXXXXXXX', DIR => $tmp, CLEANUP => 1);
    write_file("$shim/v.c", <<'C');
#include <stdio.h>
#include <stdlib.h>
unsigned ZSTD_versionNumber(void) {
    unsigned v = 0;
    FILE *f = fopen(getenv("ZT_VERSION_FILE"), "r");
    if (f) {
        if (fscanf(f, "%u", &v) != 1) {
            v = 0;
        }
        fclose(f);
    }
    return v;
}
const char *ZSTD_versionString(void) {
    static char s[32];
    unsigned v = ZSTD_versionNumber();
    snprintf(s, sizeof(s), "%u.%u.%u", v / 10000, v / 100 % 100, v % 100);
    return s;
}
C
    system("cc -shared -fPIC -o $shim/v.so $shim/v.c") == 0 or die "shim build failed";
    write_file("$shim/version", "$built\n");
    my $v = start_httpd(env => { LD_PRELOAD => "$shim/v.so", ZT_VERSION_FILE => "$shim/version" },
                        files => { 'page.html' => $page },
                        conf => "ZstdDczDictionary $one_file\n"
                              . "AddOutputFilterByType ZSTD_COMPRESS text/html\n");
    $v->error_log_until(qr/resuming normal operations/);
    $log = $v->restart('USR1');
    like(join("\n", notices($log)), qr/; kept from the previous load: the file and 1 of 1 CDicts$/,
         'premise: with the same libzstd version the file and its CDict are kept');
    write_file("$shim/version", "$other\n");
    $log = $v->restart('USR1');
    my $old = join('.', int($built / 10000), int($built / 100) % 100, $built % 100);
    my $new = join('.', int($other / 10000), int($other / 100) % 100, $other % 100);
    like($log, qr/AH30335: libzstd \Q$new\E replaced \Q$old\E: mod_zstd reads its dcz dictionaries again, and the 1 CDicts made with the old libzstd stay allocated until httpd stops/,
         'another libzstd version: the notice says so');
    like(join("\n", notices($log)), qr/^ZstdDczDictionary '\Q$one_file\E': 200000 bytes, SHA-256 $one_hex, 1 CDicts of \d+ bytes in total, br copy '\Q$one_file\E\.br' of 15 bytes$/,
         'another libzstd version: the file is read again, nothing is kept');
    is(dcz($v, $one_file, $one_hex), $page, 'another libzstd version: dcz decodes');
    $v->stop;
}

done_testing();
