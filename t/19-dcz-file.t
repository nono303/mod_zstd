# dcz: the dictionary file, its name, its checks and its log line.

use strict;
use warnings;

use Test::More;
use Cwd qw(realpath);
use Digest::SHA qw(sha256_hex);
use File::Temp qw(tempdir);
use POSIX qw(mkfifo);
use ZstdTest;

my $tmp = $ENV{ZT_TMP} || File::Spec->tmpdir;
my $dir = realpath(tempdir('dczf-XXXXXXXX', DIR => $tmp, CLEANUP => 1));
my $bad = realpath(tempdir('dczb-XXXXXXXX', DIR => $tmp, CLEANUP => 1));

my $dict = gen_text(100_000, 51);
my $hex = sha256_hex($dict);
my $HEX = uc $hex;
my $mixed = join('', map { $_ % 2 ? uc substr($hex, $_, 1) : substr($hex, $_, 1) }
                         0 .. 63);
die "the test hash has no mixed case form\n" if $mixed eq $hex || $mixed eq $HEX;
my $etag = '"' . substr($hex, 0, 16) . '"';
write_file("$dir/site-$_.dict", $dict) for ($hex, $HEX, $mixed);
symlink("site-$hex.dict", "$dir/current.dict") or die "symlink: $!";

my $claimed = sha256_hex('not the dictionary');
write_file("$dir/wrong-$claimed.dict", $dict);

sub notices {
    my ($log) = @_;
    return $log =~ /(ZstdDczDictionary '[^']*': .*)$/mg;
}

# Serve one file and return the first response for the URI.
sub serve {
    my ($line) = @_;
    my $s = start_httpd(conf => "$line\n");
    my $r = $s->get('/zstd-dcz-dictionary');
    $s->stop;
    return $r;
}

for my $name ($hex, $HEX, $mixed) {
    my $r = serve("ZstdDczDictionary $dir/site-$name.dict");
    is(sha256_hex($r->{body}) . ' ' . $r->header('ETag'), "$hex $etag",
       ($name eq $hex ? 'a lower' : $name eq $HEX ? 'an upper' : 'a mixed')
       . ' case name serves the file under the lower case hash');
}

my $r = serve("ZstdDczDictionary $dir/current.dict");
is(sha256_hex($r->{body}) . ' ' . $r->header('ETag'), "$hex $etag",
   'a symlink to a hashed name serves the file');

$r = serve("ZstdDczDictionary $dir/wrong-$claimed.dict");
is(sha256_hex($r->{body}) . ' ' . $r->header('ETag'),
   "$hex \"" . substr($claimed, 0, 16) . '"',
   'a name with the wrong hash serves the file under that hash');

$r = serve("ZstdDczDictionary wrong-$claimed.dict\nServerRoot $dir");
is(sha256_hex($r->{body}), $hex, 'a relative name is relative to ServerRoot');

# The log line, once for each configuration load.
my $s = start_httpd(conf => "ZstdDczDictionary $dir/site-$HEX.dict\n");
my $log = $s->error_log_until(qr/resuming normal operations/);
my @n = notices($log);
is(scalar(@n), 1, 'startup logs the file once');
like($n[0] // '', qr/^ZstdDczDictionary '\Q$dir\E\/site-$HEX\.dict': 100000 bytes, SHA-256 $hex, 1 CDicts of \d+ bytes in total$/,
     'the log line gives the file, its size, the hash in lower case and the CDicts');
unlike($log, qr/\[zstd:error\]|AH00526/, 'no error at startup');
kill('USR1', $s->pid);
$log = $s->error_log_until(qr/resuming normal operations.*resuming normal operations/s);
is(scalar(() = notices($log)), 2, 'a graceful restart logs it again');
is(sha256_hex($s->get('/zstd-dcz-dictionary')->{body}), $hex,
   'served after a graceful restart');
$s->stop;

$s = start_httpd(conf => "ZstdDczDictionary $dir/current.dict\n");
@n = notices($s->error_log_until(qr/resuming normal operations/));
like($n[0] // '', qr/^ZstdDczDictionary '\Q$dir\E\/site-$hex\.dict': /,
     'the log line names the resolved path');
$s->stop;

$s = start_httpd(conf => "ZstdDczDictionary $dir/current.dict\n"
    . "ZstdCompressionLevel 3\n"
    . "<VirtualHost 127.0.0.1:__PORT__>\n    ServerName a.test\n</VirtualHost>\n"
    . "<VirtualHost 127.0.0.1:__PORT__>\n    ServerName b.test\n"
    . "    ZstdDczDictionary $dir/site-$hex.dict\n</VirtualHost>\n"
    . "<VirtualHost 127.0.0.1:__PORT__>\n    ServerName c.test\n"
    . "    ZstdCompressionLevel 5\n</VirtualHost>\n"
    . "<VirtualHost 127.0.0.1:__PORT__>\n    ServerName d.test\n"
    . "    ZstdCompressionLevel 3\n</VirtualHost>\n");
@n = notices($s->error_log_until(qr/resuming normal operations/));
is(scalar(@n), 1, 'a file named twice is loaded once');
like($n[0] // '', qr/, 2 CDicts of \d+ bytes in total$/,
     'one CDict for each level in use: 3 here and for b.test, which inherits it, 5 for c.test');
is(sha256_hex($s->get('/zstd-dcz-dictionary', headers => ['Host: c.test'])->{body}), $hex,
   'a virtual host with its own level takes the main server\'s file');
$s->stop;

$s = start_httpd(conf => "ZstdDczDictionary $dir/site-$hex.dict\nZstdDcz Off\n");
@n = notices($s->error_log_until(qr/resuming normal operations/));
is(scalar(@n), 0, 'a file that no serving server names is not loaded');
$s->stop;

# CDict tables: at least 2^18 entries, and level 19's above 19.
sub cdict_bytes {
    my ($file, $level) = @_;
    my $srv = start_httpd(conf => "ZstdDczDictionary $file\nZstdCompressionLevel $level\n");
    my ($line) = notices($srv->error_log_until(qr/resuming normal operations/));
    $srv->stop;
    return ($line // '') =~ /, 1 CDicts of (\d+) bytes/ ? $1 : -1;
}
my $small = gen_text(65_536, 52);
my $small_hex = sha256_hex($small);
write_file("$dir/small-$small_hex.dict", $small);
ok(cdict_bytes("$dir/small-$small_hex.dict", 1) >= 4 * 2**18,
   'level 1: the hash table of a 64 KB file has 2^18 entries');
my $mid = gen_text(262_144, 53);
my $mid_hex = sha256_hex($mid);
write_file("$dir/mid-$mid_hex.dict", $mid);
ok(cdict_bytes("$dir/mid-$mid_hex.dict", 3) >= 8 * 2**18,
   'level 3: hash and chain tables of a 256 KB file have 2^18 entries each');
my $big = gen_text(2 * 1024 * 1024, 54);
my $big_hex = sha256_hex($big);
write_file("$dir/big-$big_hex.dict", $big);
my $c19 = cdict_bytes("$dir/big-$big_hex.dict", 19);
ok($c19 > 0, 'level 19: a CDict for a 2 MiB file');
is(cdict_bytes("$dir/big-$big_hex.dict", 22), $c19,
   'level 22: the CDict of a 2 MiB file is as large as level 19\'s');

my ($rc, $out) = config_test(conf => "ZstdDczDictionary $dir/site-$hex.dict\n");
is($rc, 0, 'httpd -t passes');
is(scalar(() = notices($out)), 0, 'httpd -t builds nothing and logs no line');

# Names that break the rule, and files that are not usable.
sub fails {
    my ($conf, $re, $name) = @_;
    my ($rc, $out) = config_test(conf => $conf, timeout => 10);
    is($rc, 1, "$name: httpd -t fails");
    like($out, $re, "$name: the message");
}

# The directive checks the file whether or not a server serves it: on line 2
# of an included file, and on line 4 after "ZstdDcz Off".
my $inc = 0;
sub fails_at_directive {
    my ($path, $re, $name) = @_;
    for my $off (0, 1) {
        my $file = "$bad/inc" . ++$inc . '.conf';
        write_file($file, ($off ? "ZstdDcz Off\n\n# served nowhere\n" : "# the file\n")
                          . "ZstdDczDictionary $path\n");
        my $n = $off ? 4 : 2;
        my ($rc, $out) = config_test(conf => "Include $file\n", timeout => 10);
        like("$rc $out", qr/^1 .*Syntax error on line $n of \Q$file\E:\n$re/s,
             $name . ($off ? ', ZstdDcz Off' : '') . ": syntax error on line $n");
    }
}

write_file("$bad/nohash.dict", $dict);
fails_at_directive("$bad/nohash.dict",
                   qr/ZstdDczDictionary '\Q$bad\E\/nohash\.dict' resolves to '\Q$bad\E\/nohash\.dict', whose name must have exactly one run of 64 hex digits, the SHA-256 of the file/,
                   'a name without a hash');
symlink('nohash.dict', "$bad/link.dict") or die "symlink: $!";
fails("ZstdDczDictionary $bad/link.dict",
      qr/'\Q$bad\E\/link\.dict' resolves to '\Q$bad\E\/nohash\.dict',/,
      'a symlink to a name without a hash');
write_file("$bad/two-$hex-$claimed.dict", $dict);
fails("ZstdDczDictionary $bad/two-$hex-$claimed.dict",
      qr/has more than one run of 64 hex digits in its name, it must have exactly one, the SHA-256 of the file/,
      'a name with two hashes');
write_file("$bad/a$hex.dict", $dict);
fails("ZstdDczDictionary $bad/a$hex.dict", qr/whose name must have exactly one run/,
      'a run of 65 hex digits');
mkdir("$bad/h$hex") or die "mkdir: $!";
write_file("$bad/h$hex/site.dict", $dict);
fails("ZstdDczDictionary $bad/h$hex/site.dict",
      qr/'\Q$bad\E\/h$hex\/site\.dict' resolves to '\Q$bad\E\/h$hex\/site\.dict', whose name/,
      'a hash in a directory name does not count');
my $empty = sha256_hex('');
write_file("$bad/empty-$empty.dict", '');
fails_at_directive("$bad/empty-$empty.dict",
                   qr/ZstdDczDictionary '\Q$bad\E\/empty-$empty\.dict' is empty/, 'an empty file');
mkfifo("$bad/fifo-$hex.dict", 0600) or die "mkfifo: $!";
fails_at_directive("$bad/fifo-$hex.dict",
                   qr/ZstdDczDictionary '\Q$bad\E\/fifo-$hex\.dict' is not a regular file/,
                   'a FIFO, at once');
mkdir("$bad/dir-$hex.dict") or die "mkdir: $!";
fails_at_directive("$bad/dir-$hex.dict",
                   qr/ZstdDczDictionary '\Q$bad\E\/dir-$hex\.dict' is not a regular file/,
                   'a directory');
open(my $fh, '>', "$bad/big-$hex.dict") or die "$bad/big-$hex.dict: $!";
truncate($fh, 100 * 1024 * 1024 + 1) or die "truncate: $!";
close($fh);
fails_at_directive("$bad/big-$hex.dict",
                   qr/ZstdDczDictionary '\Q$bad\E\/big-$hex\.dict' is larger than 104857600 bytes/,
                   'a file over 100 MiB');
open($fh, '>', "$dir/max-$hex.dict") or die "$dir/max-$hex.dict: $!";
truncate($fh, 100 * 1024 * 1024) or die "truncate: $!";
close($fh);
($rc, $out) = config_test(conf => "ZstdDczDictionary $dir/max-$hex.dict\n");
is($rc, 0, 'a file of exactly 100 MiB passes httpd -t');
unlink("$dir/max-$hex.dict");
fails_at_directive("$bad/missing.dict",
                   qr/ZstdDczDictionary: cannot resolve '\Q$bad\E\/missing\.dict': /,
                   'a missing file without a hash');
fails_at_directive("$bad/missing-$hex.dict",
                   qr/ZstdDczDictionary: cannot open '\Q$bad\E\/missing-$hex\.dict': /,
                   'a missing file with a hash');
write_file("$bad/noread-$hex.dict", $dict, 0);
SKIP: {
    skip 'root reads any file', 2 if $> == 0;
    fails_at_directive("$bad/noread-$hex.dict",
                       qr/ZstdDczDictionary: cannot open '\Q$bad\E\/noread-$hex\.dict': Permission denied/,
                       'an unreadable file');
}

# A file that passes the check and fails when it is read: the error names
# the line of the directive, and under ZstdDcz Off nothing reads the file.
SKIP: {
    my $sys = '/sys/devices/system/cpu/online';
    skip "$sys does not report more bytes than it holds", 2
        unless -f $sys && -s $sys > length(read_file($sys));
    symlink($sys, "$bad/eof-$hex.dict") or die "symlink: $!";
    my $file = "$bad/eof.conf";
    write_file($file, "# the file\n\nZstdDczDictionary $bad/eof-$hex.dict\n");
    ($rc, $out) = config_test(conf => "Include $file\n", timeout => 10);
    like("$rc $out",
         qr/^1 .*AH30343: Error on line 3 of \Q$file\E: ZstdDczDictionary '\Q$bad\E\/eof-$hex\.dict' ended after ${\ length(read_file($sys))} of ${\ -s $sys} bytes/s,
         'a file that ends before its size: the error gives the line of its directive');
    write_file($file, "ZstdDcz Off\nZstdDczDictionary $bad/eof-$hex.dict\n");
    ($rc, $out) = config_test(conf => "Include $file\n", timeout => 10);
    is($rc, 0, 'a file that ends before its size, ZstdDcz Off: not read') or diag($out);
}
SKIP: {
    my $load = rename_module();
    skip 'no apxs for the module that swaps the file', 4 unless $load;
    my $file = "$bad/swap.conf";
    my $swap = sub {
        my ($conf) = @_;
        write_file("$bad/swap-$hex.dict", $dict);
        write_file("$bad/swap-empty", '');
        write_file($file, $conf);
        return config_test(conf => "${load}Include $file\n", timeout => 10);
    };
    ($rc, $out) = $swap->("# the file\nZstdDczDictionary $bad/swap-$hex.dict\n"
                          . "ZtRename $bad/swap-empty $bad/swap-$hex.dict\n");
    like("$rc $out",
         qr/^1 .*AH30343: Error on line 2 of \Q$file\E: ZstdDczDictionary '\Q$bad\E\/swap-$hex\.dict' is empty/s,
         'a file emptied after its check: the error gives the line of its directive');
    ($rc, $out) = $swap->("ZstdDcz Off\nZstdDczDictionary $bad/swap-$hex.dict\n"
                          . "ZtRename $bad/swap-empty $bad/swap-$hex.dict\n");
    is($rc, 0, 'a file emptied after its check, ZstdDcz Off: not read') or diag($out);
    ($rc, $out) = $swap->("ZstdDcz Off\n\nZstdDczDictionary $bad/swap-$hex.dict\n"
                          . "ZtRename $bad/swap-empty $bad/swap-$hex.dict\n"
                          . "<VirtualHost 127.0.0.1:80>\n    ServerName on.test\n"
                          . "    ZstdDcz On\n</VirtualHost>\n");
    like("$rc $out",
         qr/^1 .*AH30343: Error on line 3 of \Q$file\E: ZstdDczDictionary '\Q$bad\E\/swap-$hex\.dict' is empty/s,
         'a virtual host that serves the main server\'s file reads it, and the error gives the main server\'s line');
    ($rc, $out) = $swap->("ZstdDcz Off\nZstdDczDictionary $bad/swap-$hex.dict\n"
                          . "<VirtualHost 127.0.0.1:80>\n    ServerName on.test\n    ZstdDcz On\n"
                          . "    ZstdDczDictionary $bad/swap-$hex.dict\n</VirtualHost>\n"
                          . "ZtRename $bad/swap-empty $bad/swap-$hex.dict\n");
    like("$rc $out",
         qr/^1 .*AH30343: Error on line 6 of \Q$file\E: ZstdDczDictionary '\Q$bad\E\/swap-$hex\.dict' is empty/s,
         'a virtual host that names the main server\'s file again: the error gives the virtual host\'s line');
}
fails("<Directory \"__ROOT__/htdocs\">\n    ZstdDczDictionary $dir/site-$hex.dict\n</Directory>",
      qr/ZstdDczDictionary not allowed in <Directory> context/, 'ZstdDczDictionary in a Directory');
fails("<Location />\n    ZstdDczDictionaryURI /d\n</Location>",
      qr/ZstdDczDictionaryURI not allowed in <Location> context/, 'ZstdDczDictionaryURI in a Location');
fails("ZstdDczDictionary $dir/site-$hex.dict\nZstdDczDictionary $dir/site-$hex.dict",
      qr/ZstdDczDictionary can be set only once for a server/, 'two ZstdDczDictionary lines');
fails("ZstdDcz maybe", qr/ZstdDcz must be On or Off/, 'ZstdDcz takes On or Off');

for my $case (['dict', qr/ZstdDczDictionaryURI must start with '\/'/],
              ['/', qr/ZstdDczDictionaryURI must not be '\/'/],
              ['/a%20b', qr/ZstdDczDictionaryURI has a character that a URI path cannot carry unencoded/],
              ['/a?b', qr/has a character that a URI path cannot carry unencoded/],
              ['/a//b', qr/ZstdDczDictionaryURI must be a normalized path without '\/\/', '\/\.\/', '\/\.\.\/' or a trailing '\/\.' or '\/\.\.'/],
              ['/a/./b', qr/must be a normalized path/],
              ['/a/../b', qr/must be a normalized path/],
              ['/a/.', qr/must be a normalized path/],
              ['/a/..', qr/must be a normalized path/]) {
    fails("ZstdDczDictionaryURI $case->[0]", $case->[1], "ZstdDczDictionaryURI $case->[0]");
}
for my $uri ('/a/', '/a.b/c-d_e~f', "/!\$&'()*+,;=:\@x", '/.well-known/x', '/a...') {
    ($rc, $out) = config_test(conf => "ZstdDczDictionaryURI \"$uri\"\n");
    is($rc, 0, "ZstdDczDictionaryURI $uri passes");
}

done_testing();
