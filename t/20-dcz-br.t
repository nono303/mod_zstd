# dcz: the brotli copy of the dictionary, from FILE.br.

use strict;
use warnings;

use Test::More;
use Cwd qw(realpath);
use Digest::MD5 qw(md5_hex);
use Digest::SHA qw(sha256_hex);
use File::Temp qw(tempdir);
use POSIX qw(mkfifo);
use ZstdTest;

my $tmp = $ENV{ZT_TMP} || File::Spec->tmpdir;
my $dir = realpath(tempdir('dczr-XXXXXXXX', DIR => $tmp, CLEANUP => 1));
my $have_brotli = system('brotli --version > /dev/null 2>&1') == 0;

sub brotli {
    my ($path) = @_;
    if ($have_brotli) {
        system('brotli', '-q', '11', '-w', '24', '-k', '-f', $path) == 0
            or die "brotli failed";
    } else {
        write_file("$path.br", "not checked\n");
    }
    return read_file("$path.br");
}

sub unbrotli {
    my ($data) = @_;
    my $d = tempdir('unbr-XXXXXXXX', DIR => $tmp, CLEANUP => 1);
    write_file("$d/in.br", $data);
    system("brotli -d -c '$d/in.br' > '$d/out' 2>/dev/null") == 0 or return undef;
    return read_file("$d/out");
}

sub copy_etag {
    my ($hex, $body) = @_;
    return '"' . substr($hex, 0, 16) . '-' . substr(md5_hex($body), 0, 8) . '"';
}

my $dict = gen_text(120_000, 61);
my $hex = sha256_hex($dict);
write_file("$dir/site-$hex.dict", $dict);
my $br = brotli("$dir/site-$hex.dict");
my $etag = '"' . substr($hex, 0, 16) . '"';
my $br_etag = copy_etag($hex, $br);

my $nobr = gen_text(90_000, 62);
my $nobr_hex = sha256_hex($nobr);
write_file("$dir/nobr-$nobr_hex.dict", $nobr);

my $target = gen_text(80_000, 63);
my $target_hex = sha256_hex($target);
mkdir("$dir/store") or die "mkdir: $!";
mkdir("$dir/links") or die "mkdir: $!";
write_file("$dir/store/site-$target_hex.dict", $target);
write_file("$dir/store/site-$target_hex.dict.br", "the sibling of the target\n");
symlink("../store/site-$target_hex.dict", "$dir/links/current.dict") or die "symlink: $!";
write_file("$dir/links/current.dict.br", "not the sibling of the target\n");

my $junk = gen_text(70_000, 64);
my $junk_hex = sha256_hex($junk);
write_file("$dir/junk-$junk_hex.dict", $junk);
write_file("$dir/junk-$junk_hex.dict.br", "not brotli at all\n");

my $s = start_httpd(conf => "ZstdDczDictionary $dir/site-$hex.dict\n"
    . "<VirtualHost 127.0.0.1:__PORT__>\n    ServerName main.test\n</VirtualHost>\n"
    . "<VirtualHost 127.0.0.1:__PORT__>\n    ServerName nobr.test\n"
    . "    ZstdDczDictionary $dir/nobr-$nobr_hex.dict\n</VirtualHost>\n"
    . "<VirtualHost 127.0.0.1:__PORT__>\n    ServerName link.test\n"
    . "    ZstdDczDictionary $dir/links/current.dict\n</VirtualHost>\n"
    . "<VirtualHost 127.0.0.1:__PORT__>\n    ServerName junk.test\n"
    . "    ZstdDczDictionary $dir/junk-$junk_hex.dict\n</VirtualHost>\n");

sub dict_get {
    my ($ae, @more) = @_;
    return $s->get('/zstd-dcz-dictionary',
                   headers => [defined $ae ? "Accept-Encoding: $ae" : (), @more]);
}

my $r = dict_get('br, zstd');
is($r->{code}, 200, 'br, zstd: 200');
is($r->header('Content-Encoding'), 'br', 'br, zstd: the br copy');
is($r->{body}, $br, 'br, zstd: the bytes of FILE.br');
is($r->header('Content-Length'), length($br), 'br, zstd: Content-Length of the br copy');
is($r->header('ETag'), $br_etag, 'br, zstd: its own strong ETag');
is($r->header('Vary'), 'Accept-Encoding', 'br, zstd: Vary');
is($r->header('Use-As-Dictionary'), 'match="/*"', 'br, zstd: Use-As-Dictionary');
is($r->header('Content-Type'), 'application/octet-stream', 'br, zstd: the type');
SKIP: {
    skip 'no brotli CLI', 1 unless $have_brotli;
    is(sha256_hex(unbrotli($r->{body}) // ''), $hex, 'the br copy decodes to the file');
}

my %want = ('br' => 'br', 'zstd' => 'zstd', 'br;q=0.5, zstd' => 'zstd',
            'br;q=0, zstd' => 'zstd', 'zstd;q=0.5, br;q=0.5' => 'br',
            'zstd;q=0.4, br;q=0.5' => 'br', 'gzip' => 'none', 'br;q=0' => 'none',
            'BR' => 'br', 'gzip, br;q=0.1' => 'br');
for my $ae (sort keys %want) {
    $r = dict_get($ae);
    is($r->header('Content-Encoding') // 'none', $want{$ae}, "$ae gets $want{$ae}");
}
is(sha256_hex(dict_get('gzip')->{body}), $hex, 'gzip alone gets the raw bytes');

$r = $s->get('/zstd-dcz-dictionary', method => 'HEAD', headers => ['Accept-Encoding: br']);
is(($r->header('Content-Encoding') // '') . ' ' . ($r->header('Content-Length') // '')
   . ' ' . ($r->header('ETag') // ''), 'br ' . length($br) . " $br_etag",
   'HEAD with br gets the headers of the br copy');
is(dict_get('br', "If-None-Match: $br_etag")->{code}, 304,
   'If-None-Match with the br ETag and br: 304');
is(dict_get('br', "If-None-Match: $etag")->{code}, 200,
   'If-None-Match with the raw ETag and br: 200');
is(dict_get(undef, "If-None-Match: $br_etag")->{code}, 200,
   'If-None-Match with the br ETag without br: 200');
$r = dict_get('br', 'Range: bytes=5-24');
is($r->{code} . ' ' . $r->{body}, '206 ' . substr($br, 5, 20), 'a range of the br copy');

$r = $s->get('/zstd-dcz-dictionary', headers => ['Host: nobr.test', 'Accept-Encoding: br, zstd']);
is(($r->header('Content-Encoding') // '') . ' ' . sha256_hex(zstd_decode($r->{body}) // ''),
   "zstd $nobr_hex", 'without a .br, br, zstd gets the zstd copy');
$r = $s->get('/zstd-dcz-dictionary', headers => ['Host: nobr.test', 'Accept-Encoding: br']);
is(($r->header('Content-Encoding') // 'none') . ' ' . sha256_hex($r->{body}),
   "none $nobr_hex", 'without a .br, br alone gets the raw bytes');

$r = $s->get('/zstd-dcz-dictionary', headers => ['Host: link.test', 'Accept-Encoding: br']);
is($r->{body}, "the sibling of the target\n", 'a symlinked name takes the .br next to the target');

$r = $s->get('/zstd-dcz-dictionary', headers => ['Host: junk.test', 'Accept-Encoding: br']);
is($r->{body}, "not brotli at all\n", 'the .br goes out as it is, unchecked');

my $log = $s->error_log_until(qr/resuming normal operations/);
my %lines = map { /^ZstdDczDictionary '([^']*)'/ ? ($1 => $_) : () }
            $log =~ /(ZstdDczDictionary '[^']*': .*)$/mg;
like($lines{"$dir/site-$hex.dict"} // '',
     qr/, br copy '\Q$dir\E\/site-$hex\.dict\.br' of ${\ length($br)} bytes$/,
     'the log line gives the .br and its size');
unlike($lines{"$dir/nobr-$nobr_hex.dict"} // 'br copy', qr/br copy/,
       'a file without a .br has no br part in its log line');
like($lines{"$dir/store/site-$target_hex.dict"} // '',
     qr/, br copy '\Q$dir\E\/store\/site-$target_hex\.dict\.br' of 26 bytes$/,
     'the log line names the .br next to the target');

my $bad = realpath(tempdir('dczrb-XXXXXXXX', DIR => $tmp, CLEANUP => 1));

# The directive checks the .br whether or not a server serves the file: on
# line 2 of an included file, and on line 3 after "ZstdDcz Off".
my $inc = 0;
sub fails {
    my ($path, $re, $name) = @_;
    for my $off (0, 1) {
        my $file = "$bad/inc" . ++$inc . '.conf';
        write_file($file, ($off ? "ZstdDcz Off\n" : '') . "\nZstdDczDictionary $path\n");
        my $n = $off ? 3 : 2;
        my ($rc, $out) = config_test(conf => "Include $file\n", timeout => 10);
        like("$rc $out", qr/^1 .*Syntax error on line $n of \Q$file\E:\n$re/s,
             $name . ($off ? ', ZstdDcz Off' : '') . ": syntax error on line $n");
    }
}

write_file("$bad/ebr-$hex.dict", $dict);
write_file("$bad/ebr-$hex.dict.br", '');
fails("$bad/ebr-$hex.dict",
      qr/ZstdDczDictionary '\Q$bad\E\/ebr-$hex\.dict\.br' is empty/, 'an empty .br');
write_file("$bad/fbr-$hex.dict", $dict);
mkfifo("$bad/fbr-$hex.dict.br", 0600) or die "mkfifo: $!";
fails("$bad/fbr-$hex.dict",
      qr/ZstdDczDictionary '\Q$bad\E\/fbr-$hex\.dict\.br' is not a regular file/,
      'a FIFO as the .br, at once');
write_file("$bad/dbr-$hex.dict", $dict);
mkdir("$bad/dbr-$hex.dict.br") or die "mkdir: $!";
fails("$bad/dbr-$hex.dict",
      qr/ZstdDczDictionary '\Q$bad\E\/dbr-$hex\.dict\.br' is not a regular file/,
      'a directory as the .br');
write_file("$bad/nbr-$hex.dict", $dict);
write_file("$bad/nbr-$hex.dict.br", $br, 0);
SKIP: {
    skip 'root reads any file', 2 if $> == 0;
    fails("$bad/nbr-$hex.dict",
          qr/ZstdDczDictionary: cannot open '\Q$bad\E\/nbr-$hex\.dict\.br': Permission denied/,
          'an unreadable .br');
}
write_file("$bad/bbr-$hex.dict", $dict);
open(my $fh, '>', "$bad/bbr-$hex.dict.br") or die "$bad/bbr-$hex.dict.br: $!";
truncate($fh, 100 * 1024 * 1024 + 1) or die "truncate: $!";
close($fh);
fails("$bad/bbr-$hex.dict",
      qr/ZstdDczDictionary '\Q$bad\E\/bbr-$hex\.dict\.br' is larger than 104857600 bytes/,
      'a .br over 100 MiB');

# A .br emptied after its check fails when it is read, and only where a
# server serves the file.
SKIP: {
    my $load = rename_module();
    skip 'no apxs for the module that swaps the file', 2 unless $load;
    my $file = "$bad/swap.conf";
    my $swap = sub {
        my ($conf) = @_;
        write_file("$bad/swap-$hex.dict", $dict);
        write_file("$bad/swap-$hex.dict.br", $br);
        write_file("$bad/swap-empty", '');
        write_file($file, $conf);
        return config_test(conf => "${load}Include $file\n", timeout => 10);
    };
    my ($rc, $out) = $swap->("\nZstdDczDictionary $bad/swap-$hex.dict\n"
                             . "ZtRename $bad/swap-empty $bad/swap-$hex.dict.br\n");
    like("$rc $out",
         qr/^1 .*AH30343: Error on line 2 of \Q$file\E: ZstdDczDictionary '\Q$bad\E\/swap-$hex\.dict\.br' is empty/s,
         'a .br emptied after its check: the error gives the line of its directive');
    ($rc, $out) = $swap->("ZstdDcz Off\nZstdDczDictionary $bad/swap-$hex.dict\n"
                          . "ZtRename $bad/swap-empty $bad/swap-$hex.dict.br\n");
    is($rc, 0, 'a .br emptied after its check, ZstdDcz Off: not read') or diag($out);
}

done_testing();
