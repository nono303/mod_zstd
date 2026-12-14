# README.md: every apache example loads with httpd -t, and the main ones do
# what the README says. ZT_README names the README (default: ../README.md
# next to t/).

use strict;
use warnings;

use Test::More;
use FindBin;
use File::Path qw(make_path);
use Digest::SHA qw(sha256 sha256_hex);
use MIME::Base64 qw(encode_base64);
use ZstdTest;

my $md = read_file($ENV{ZT_README} || "$FindBin::Bin/../README.md");
$md =~ s/\r\n/\n/g;
my @blocks = $md =~ /^```apache\n(.*?)^```\n/msg;
my @sh = $md =~ /^```sh\n(.*?)^```\n/msg;
my %block;
for my $b (@blocks) {
    my $name = $b =~ /FilterDeclare COMPRESS_ZSTD/ ? 'main'
             : $b =~ /ZSTD_COMPRESS;BROTLI_COMPRESS;DEFLATE/ ? 'order'
             : $b =~ /ZstdStatic On/ ? 'static'
             : $b =~ /ZstdDczDictionary / ? 'dcz'
             : $b =~ / early$/m ? 'early'
             : "other " . (keys(%block) + 1);
    $block{$name} = $b;
}
my ($rename) = grep { /^mv /m } @sh;
my ($check) = grep { /readlink -f/ } @sh;
my ($mkzst) = map { /^(zstd .*-k .*)$/m } @sh;
for my $want (qw(main order static dcz early)) {
    die "README.md has no '$want' example\n" unless $block{$want};
}
die "README.md lacks the dictionary rename, check loop or zstd -k example\n"
    unless $rename && $check && $mkzst;

my %loaded = map { $_ => 1 } qw(mpm_event unixd authz_core mime log_config dir filter
                                headers setenvif cgid alias env zstd);

# The block without LoadModule lines, and the modules they name.
sub config {
    my (@b) = @_;
    my ($conf, @mods) = ('');
    for my $line (map { split /\n/ } @b) {
        if ($line =~ /^\s*LoadModule\s+\w+\s+\S*mod_(\w+)\.so/) {
            push @mods, $1 unless $loaded{$1};
            next;
        }
        $conf .= "$line\n";
    }
    return (conf => $conf, modules => \@mods);
}

# Run a README shell example in directory $d.
sub run_sh {
    my ($script, $d) = @_;
    $script =~ s/^d=.*$/d='$d'/m;
    $script =~ s/^apachectl .*$//m;
    $script =~ s/^brotli .*$//m if system('brotli --version > /dev/null 2>&1') != 0;
    write_file("$d/.run.sh", $script);
    my $out = `sh -e '$d/.run.sh' 2>&1`;
    unlink("$d/.run.sh");
    return ($? >> 8, $out);
}

# The rename example puts a site.dict in place as conf/dcz/current.dict.
my $dict = gen_text(60_000, 25);
my $dict_hex = sha256_hex($dict);
my $page = substr($dict, 1000, 20_000) . gen_text(5_000, 26);
my $rename_rc;
sub dcz_files {
    my ($root) = @_;
    my $d = "$root/conf/dcz";
    make_path($d);
    write_file("$d/site.dict", $dict);
    my ($rc, $out) = run_sh($rename, $d);
    diag($out) if $rc;
    $rename_rc = $rc if !defined $rename_rc || $rc;
}

for my $name (sort keys %block) {
    my ($rc, $out) = config_test(config($block{$name}), prepare => \&dcz_files);
    $out =~ s/^Syntax OK\n//m;
    ok($rc == 0 && $out eq '', "'$name' example: httpd -t passes without messages") or diag($out);
}
is($rename_rc, 0, 'the rename example runs');

my $s = start_httpd(config($block{dcz}), prepare => \&dcz_files,
                    files => { 'p.html' => $page });
my $d = $s->root . '/conf/dcz';
ok(-l "$d/current.dict" && readlink("$d/current.dict") eq "site-$dict_hex.dict",
   'the rename example points current.dict at site-<hash>.dict');
my ($rc, $out) = run_sh($check, $d);
is("$rc $out", '0 ', 'the check loop finds nothing to report');
my $r = $s->get('/zstd-dcz-dictionary');
ok($r->{code} == 200 && $r->{body} eq $dict, 'dcz example: the dictionary URI serves the file');
$r = $s->get('/p.html');
like($r->header('Link') // '', qr{^</zstd-dcz-dictionary\?h=\Q@{[substr($dict_hex, 0, 16)]}\E>; rel="compression-dictionary"$},
     'dcz example: a page carries the offer');
my @dcz = ('Accept-Encoding: dcz, zstd', 'Available-Dictionary: :' . encode_base64(sha256($dict), '') . ':');
$r = $s->get('/p.html', headers => \@dcz);
ok(($r->header('Content-Encoding') // '') eq 'dcz'
   && (zstd_decode(substr($r->{body}, 40), "$d/current.dict") // '') eq $page,
   'dcz example: a client with the dictionary gets dcz');
$s->stop;

my @cors = ('Sec-Fetch-Site: cross-site', 'Sec-Fetch-Mode: cors', 'Origin: https://a.example');
$s = start_httpd(config($block{dcz}, $block{early}), prepare => \&dcz_files,
                 files => { 'p.html' => $page });
$r = $s->get('/p.html', headers => [@dcz, @cors]);
is($r->header('Content-Encoding'), 'dcz', "'early' example: a cross-site CORS request gets dcz");
$s->stop;

my $text = gen_text(20_000, 27);
$s = start_httpd(config($block{main}), files => { 'f.html' => $text, 'f.png' => $text });
$r = $s->get('/f.html', headers => ['Accept-Encoding: zstd']);
ok(($r->header('Content-Encoding') // '') eq 'zstd' && (zstd_decode($r->{body}) // '') eq $text,
   'main example: zstd');
$r = $s->get('/f.png', headers => ['Accept-Encoding: zstd']);
ok(!defined $r->header('Content-Encoding') && $r->{body} eq $text, 'main example: no zstd for .png');
$s->stop;

$s = start_httpd(config($block{order}), files => { 'f.html' => $text });
my %want = ('br, zstd' => 'zstd', 'gzip, zstd' => 'zstd', 'br;q=1, zstd;q=0.5' => 'br',
            'gzip;q=1, zstd;q=0.5' => 'gzip');
for my $ae (sort keys %want) {
    $r = $s->get('/f.html', headers => ["Accept-Encoding: $ae"]);
    is($r->header('Content-Encoding'), $want{$ae}, "order example: '$ae' gets $want{$ae}");
}
$s->stop;

my $css = "body { color: black; }\n" x 500;
$s = start_httpd(config($block{static}), files => { 'assets/style.css' => $css });
system("cd '@{[$s->root]}/htdocs/assets' && $mkzst > /dev/null 2>&1") == 0 or die "$mkzst failed";
my $zst = read_file($s->root . '/htdocs/assets/style.css.zst');
$r = $s->get('/assets/style.css', headers => ['Accept-Encoding: zstd']);
ok(($r->header('Content-Encoding') // '') eq 'zstd' && $r->{body} eq $zst,
   'static example: a zstd client gets style.css.zst');
$r = $s->get('/assets/style.css');
ok($r->{body} eq $css && ($r->header('Vary') // '') =~ /Accept-Encoding/,
   'static example: other clients get style.css with Vary');
$s->stop;

done_testing();
