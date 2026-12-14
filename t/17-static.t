# ZstdStatic: FILE.zst sent for FILE.

use strict;
use warnings;

use Test::More;
use POSIX qw(mkfifo strftime);
use ZstdTest;

sub zstd_encode {
    my ($data) = @_;
    my $dir = File::Temp::tempdir('enc-XXXXXXXX', DIR => $ENV{ZT_TMP} || File::Spec->tmpdir,
                                  CLEANUP => 1);
    write_file("$dir/in", $data);
    system('zstd', '-q', '-19', '-f', '-o', "$dir/in.zst", "$dir/in") == 0 or die "zstd failed";
    return read_file("$dir/in.zst");
}

sub gunzip {
    my ($data) = @_;
    my $dir = File::Temp::tempdir('gz-XXXXXXXX', DIR => $ENV{ZT_TMP} || File::Spec->tmpdir,
                                  CLEANUP => 1);
    write_file("$dir/in.gz", $data);
    system("gzip -d -c '$dir/in.gz' > '$dir/out' 2>/dev/null") == 0 or return undef;
    return read_file("$dir/out");
}

my $text = gen_text(30_000, 17);
my $pre = "precompressed\n" . gen_text(30_000, 18);
my $zst = zstd_encode($pre);
my $css = "body { color: black; }\n" x 200;
my $zcss = zstd_encode($css);

my %files;
for my $d (qw(on always off filt filtalways deny nolink link own other both follow odd rwd mv ht htno files ssi)) {
    $files{"$d/f.html"} = $text;
}
$files{"$_/f.html.zst"} = $zst for qw(on always off filt filtalways deny ht htno);
$files{'on/plain.html'} = $text;
$files{"$_/real.zst"} = $zst for qw(link nolink own);
$files{'idx/index.html'} = $text;
$files{'idx/index.html.zst'} = $zst;
$files{'only/g.css.zst'} = $zcss;
$files{'onlyerr/g.css.zst'} = $zcss;
$files{'err.html'} = "custom 404\n";
$files{"odd/$_.html"} = $text for qw(dir fifo noread);
$files{'odd/noread.html.zst'} = $zst;
$files{'cgi/x.cgi.zst'} = $zst;
$files{'enc/f.txt.gz'} = "not really gzip\n";
$files{'enc/f.txt.gz.zst'} = $zst;
$files{'mv/page.html'} = $text;
$files{'mv/page.html.zst'} = $zst;
$files{'ssi/page.shtml'} = "before\n<!--#include virtual=\"/ssi/inc.html\" -->\nafter\n";
$files{'ssi/inc.html'} = "included\n";
$files{'ssi/inc.html.zst'} = $zst;
$files{'files/fx.html'} = $text;
$files{'files/fx.html.zst'} = $zst;
$files{'files/fy.html'} = $text;
$files{'files/fy.html.zst'} = $zst;
$files{'ht/.htaccess'} = "ZstdStatic On\n";
$files{'htno/.htaccess'} = "ZstdStatic On\n";

my $s = start_httpd(
    modules => ['deflate', 'rewrite', 'negotiation', 'include'],
    loglevel => 'info zstd:debug',
    files => \%files,
    scripts => { 'cgi/x.cgi' => 'print "Content-Type: text/html\r\n\r\ncgi output\n";' },
    conf => <<'CONF',
AddType text/css .css
AddType text/html .shtml
AddEncoding gzip .gz
RewriteEngine On
RewriteRule ^/rw/alias\.html$ __ROOT__/htdocs/on/f.html
<Directory "__ROOT__/htdocs/on">
    ZstdStatic On
</Directory>
<Directory "__ROOT__/htdocs/always">
    ZstdStatic Always
</Directory>
<Directory "__ROOT__/htdocs/filt">
    ZstdStatic On
    SetOutputFilter ZSTD_COMPRESS;DEFLATE
</Directory>
<Directory "__ROOT__/htdocs/filtalways">
    ZstdStatic Always
    SetOutputFilter ZSTD_COMPRESS;DEFLATE
</Directory>
<Directory "__ROOT__/htdocs/deny">
    ZstdStatic On
    <Files "*.zst">
        Require all denied
    </Files>
</Directory>
<Directory "__ROOT__/htdocs/nolink">
    ZstdStatic On
    Options -FollowSymLinks
</Directory>
<Directory "__ROOT__/htdocs/link">
    ZstdStatic On
    Options +FollowSymLinks
</Directory>
<Directory "__ROOT__/htdocs/own">
    ZstdStatic On
    Options -FollowSymLinks +SymLinksIfOwnerMatch
</Directory>
<Directory "__ROOT__/htdocs/other">
    ZstdStatic On
    Options -FollowSymLinks +SymLinksIfOwnerMatch
</Directory>
<Directory "__ROOT__/htdocs/both">
    ZstdStatic On
    Options +FollowSymLinks +SymLinksIfOwnerMatch
</Directory>
<Directory "__ROOT__/htdocs/follow">
    ZstdStatic On
    Options +FollowSymLinks -SymLinksIfOwnerMatch
</Directory>
<Directory "__ROOT__/htdocs/idx">
    ZstdStatic On
    DirectoryIndex index.html
</Directory>
<Directory "__ROOT__/htdocs/odd">
    ZstdStatic Always
</Directory>
<Directory "__ROOT__/htdocs/only">
    ZstdStatic On
</Directory>
<Directory "__ROOT__/htdocs/onlyerr">
    ZstdStatic On
    ErrorDocument 404 /err.html
</Directory>
<Directory "__ROOT__/htdocs/cgi">
    ZstdStatic Always
</Directory>
<Directory "__ROOT__/htdocs/enc">
    ZstdStatic Always
</Directory>
<Directory "__ROOT__/htdocs/rwd">
    RewriteEngine On
    RewriteBase /rwd/
    RewriteRule ^alias\.html$ /on/f.html [L]
</Directory>
<Directory "__ROOT__/htdocs/mv">
    ZstdStatic On
    Options +MultiViews
</Directory>
<Directory "__ROOT__/htdocs/ht">
    AllowOverride FileInfo
</Directory>
<Directory "__ROOT__/htdocs/htno">
    AllowOverride Indexes
</Directory>
<Directory "__ROOT__/htdocs/files">
    <Files "fx.html">
        ZstdStatic On
    </Files>
</Directory>
<Directory "__ROOT__/htdocs/ssi">
    ZstdStatic Always
    Options +Includes
    AddOutputFilter INCLUDES .shtml
</Directory>
CONF
);

my $root = $s->root . '/htdocs';
my $zmtime = 1735776000;
utime($zmtime, $zmtime, "$root/on/f.html.zst") or die;
symlink('real.zst', "$root/$_/f.html.zst") or die "symlink: $!" for qw(nolink link own);
# A readable file of another owner, for SymLinksIfOwnerMatch.
my $foreign;
if ($> == 0) {
    $foreign = "$root/foreign.zst";
    write_file($foreign, $zst);
    chown(65534, 65534, $foreign) or die "chown: $!";
}
else {
    ($foreign) = grep { -f $_ && -r _ && (stat _)[4] != $> } qw(/etc/passwd /etc/hosts /etc/services);
}
die "no readable file of another owner\n" unless defined $foreign;
symlink($foreign, "$root/$_/f.html.zst") or die "symlink: $!" for qw(other both follow);
mkdir("$root/odd/dir.html.zst") or die;
mkfifo("$root/odd/fifo.html.zst", 0644) or die "mkfifo: $!";
chmod(0, "$root/odd/noread.html.zst") or die;

my $zstd = ['Accept-Encoding: zstd'];
my $identity = $s->get('/on/f.html');
my $direct = $s->get('/on/f.html.zst');

# On: a client that accepts zstd gets the .zst.
my $r = $s->get('/on/f.html', headers => $zstd);
is($r->{code}, 200, 'On: 200');
is($r->header('Content-Encoding'), 'zstd', 'On: Content-Encoding zstd');
like($r->header('Content-Type') // '', qr{^text/html}, 'On: Content-Type of the original');
ok($r->{body} eq $zst, 'On: body is the .zst file');
ok((zstd_decode($r->{body}) // '') eq $pre, 'On: body decodes to the precompressed text');
is($r->header('Content-Length'), length($zst), 'On: Content-Length of the .zst');
is($r->header('Last-Modified'), strftime('%a, %d %b %Y %H:%M:%S GMT', gmtime($zmtime)),
   'On: Last-Modified of the .zst');
is($r->header('ETag'), $direct->header('ETag'), 'On: ETag of the .zst');
isnt($r->header('ETag'), $identity->header('ETag'), 'On: ETag differs from the original');
like($r->header('Vary') // '', qr/Accept-Encoding/, 'On: Vary');
my $etag = $r->header('ETag');

ok(!defined $identity->header('Content-Encoding') && $identity->{body} eq $text,
   'On, no Accept-Encoding: the original');
like($identity->header('Vary') // '', qr/Accept-Encoding/, 'On, no Accept-Encoding: Vary');

$r = $s->get('/on/f.html', headers => ['Accept-Encoding: br;q=1, zstd;q=0.5']);
ok(!defined $r->header('Content-Encoding') && $r->{body} eq $text, 'On, br with a higher q: the original');
like($r->header('Vary') // '', qr/Accept-Encoding/, 'On, br with a higher q: Vary');
$r = $s->get('/on/f.html', headers => ['Accept-Encoding: br, zstd']);
is($r->header('Content-Encoding'), 'zstd', 'On, br and zstd with the same q: zstd');
$r = $s->get('/on/f.html', headers => ['Accept-Encoding: zstd;q=0']);
ok(!defined $r->header('Content-Encoding'), 'On, zstd;q=0: the original');

$r = $s->get('/on/plain.html', headers => $zstd);
ok(!defined $r->header('Content-Encoding') && $r->{body} eq $text, 'On, no .zst: the original');
ok(!defined $r->header('Vary'), 'On, no .zst: no Vary');

$r = $s->get('/on/f.html', method => 'HEAD', headers => $zstd);
is($r->{code}, 200, 'On, HEAD: 200');
is($r->header('Content-Encoding'), 'zstd', 'On, HEAD: Content-Encoding zstd');
is($r->header('Content-Length'), length($zst), 'On, HEAD: Content-Length of the .zst');

$r = $s->get('/on/f.html', headers => ['Accept-Encoding: zstd', 'Range: bytes=0-9']);
is($r->{code}, 206, 'On, Range: 206');
is($r->header('Content-Range'), 'bytes 0-9/' . length($zst), 'On, Range: Content-Range of the .zst');
ok($r->{body} eq substr($zst, 0, 10), 'On, Range: the first bytes of the .zst');
is($r->header('Content-Encoding'), 'zstd', 'On, Range: Content-Encoding zstd');

$r = $s->get('/on/f.html', headers => ['Accept-Encoding: zstd', "If-None-Match: $etag"]);
is($r->{code}, 304, 'On, If-None-Match with the ETag of the .zst: 304');
like($r->header('Vary') // '', qr/Accept-Encoding/, 'On, 304: Vary');
$r = $s->get('/on/f.html', headers => ['Accept-Encoding: zstd',
                                       'If-Modified-Since: ' . strftime('%a, %d %b %Y %H:%M:%S GMT', gmtime($zmtime))]);
is($r->{code}, 304, 'On, If-Modified-Since the .zst mtime: 304');
$r = $s->get('/on/f.html', headers => ['Accept-Encoding: zstd', 'If-None-Match: ' . $identity->header('ETag')]);
is($r->{code}, 200, 'On, If-None-Match with the ETag of the original: 200');
ok($r->{body} eq $zst, 'On, If-None-Match with the ETag of the original: the .zst');

# Always: every client gets the .zst, and nothing varies.
$r = $s->get('/always/f.html');
is($r->header('Content-Encoding'), 'zstd', 'Always, no Accept-Encoding: zstd');
ok($r->{body} eq $zst, 'Always, no Accept-Encoding: the .zst');
ok(!defined $r->header('Vary'), 'Always: no Vary');
$r = $s->get('/always/f.html', headers => ['Accept-Encoding: zstd;q=0']);
is($r->header('Content-Encoding'), 'zstd', 'Always, zstd;q=0: zstd');

$r = $s->get('/off/f.html', headers => $zstd);
ok(!defined $r->header('Content-Encoding') && $r->{body} eq $text, 'Off: the original');

# Neither the zstd filter nor mod_deflate compresses the .zst again.
$r = $s->get('/filt/f.html', headers => ['Accept-Encoding: gzip, zstd']);
is($r->header('Content-Encoding'), 'zstd', 'with ZSTD_COMPRESS and DEFLATE: Content-Encoding zstd only');
ok($r->{body} eq $zst, 'with ZSTD_COMPRESS and DEFLATE: the .zst as it is');
$r = $s->get('/filt/f.html', headers => ['Accept-Encoding: gzip']);
is($r->header('Content-Encoding'), 'gzip', 'with ZSTD_COMPRESS and DEFLATE, gzip client: gzip');
ok((gunzip($r->{body}) // '') eq $text, 'with ZSTD_COMPRESS and DEFLATE, gzip client: the original');
$r = $s->get('/filtalways/f.html', headers => ['Accept-Encoding: gzip']);
is($r->header('Content-Encoding'), 'zstd', 'Always with DEFLATE, gzip client: Content-Encoding zstd only');
ok($r->{body} eq $zst, 'Always with DEFLATE, gzip client: the .zst as it is');

# FILE's access checks cover the .zst: its own Require does not apply.
my $above_debug = qr/\[zstd:(?:info|notice|warn|error|crit|alert|emerg)\]/;
my $before = () = $s->error_log =~ /$above_debug/g;
$r = $s->get('/deny/f.html', headers => $zstd);
is(($r->header('Content-Encoding') // 'identity') . ' ' . ($r->{body} eq $zst ? '.zst' : 'other'),
   'zstd .zst', 'Require all denied on *.zst: FILE gets the .zst');
like($r->header('Vary') // '', qr/Accept-Encoding/, 'Require all denied on *.zst: Vary');
$r = $s->get('/deny/f.html');
ok(!defined $r->header('Content-Encoding') && $r->{body} eq $text,
   'Require all denied on *.zst, no zstd: the original');

# A .zst symlink counts as core would count it in a request for it.
$r = $s->get('/nolink/f.html', headers => $zstd);
ok(!defined $r->header('Content-Encoding') && $r->{body} eq $text, '.zst symlink with -FollowSymLinks: the original');
ok(!defined $r->header('Vary'), '.zst symlink with -FollowSymLinks: no Vary');
$r = $s->get('/link/f.html', headers => $zstd);
ok($r->{body} eq $zst, '.zst symlink with +FollowSymLinks: the .zst');
$r = $s->get('/own/f.html', headers => $zstd);
ok($r->{body} eq $zst, '.zst symlink with SymLinksIfOwnerMatch, same owner: the .zst');
$r = $s->get('/other/f.html', headers => $zstd);
ok(!defined $r->header('Content-Encoding') && $r->{body} eq $text,
   '.zst symlink with SymLinksIfOwnerMatch, another owner: the original');
$r = $s->get('/both/f.html', headers => $zstd);
ok(!defined $r->header('Content-Encoding') && $r->{body} eq $text,
   '.zst symlink with FollowSymLinks and SymLinksIfOwnerMatch, another owner: the original');
$r = $s->get('/follow/f.html', headers => $zstd);
ok($r->{body} eq read_file($foreign), '.zst symlink with FollowSymLinks, another owner: the target');
my $after_checks = () = $s->error_log =~ /$above_debug/g;
is($after_checks, $before, 'a denied .zst and refused symlinks log nothing above debug level');
is(join(' ', map { $s->get("/$_/f.html.zst")->{code} } qw(nolink link own other both follow)),
   '403 200 200 403 403 200', 'core answers the same symlinks the same way in a request for the .zst');
like($s->error_log, qr/AH30341: ZstdStatic: not sending \S*\/nolink\/f\.html\.zst: Options allow no symlink/,
     'a refused symlink: debug line');
is($s->get('/deny/f.html.zst')->{code}, 403, 'Require all denied on *.zst: the .zst itself is 403');

$r = $s->get('/idx/', headers => $zstd);
is($r->header('Content-Encoding'), 'zstd', 'DirectoryIndex: zstd');
like($r->header('Content-Type') // '', qr{^text/html}, 'DirectoryIndex: Content-Type of index.html');
ok($r->{body} eq $zst, 'DirectoryIndex: index.html.zst');

my $errors = () = $s->error_log =~ /:(?:error|crit|alert|emerg)\]/g;
for my $f (qw(dir fifo noread)) {
    $r = $s->get("/odd/$f.html", headers => $zstd, timeout => 10);
    is($r->{code}, 200, "$f .zst: 200");
    ok(!defined $r->header('Content-Encoding') && $r->{body} eq $text, "$f .zst: the original");
}
my $after = () = $s->error_log =~ /:(?:error|crit|alert|emerg)\]/g;
is($after, $errors, 'directory, FIFO and unreadable .zst: no error logged');

$r = $s->get('/only/g.css', headers => $zstd);
is($r->header('Content-Encoding'), 'zstd', 'only the .zst exists: zstd');
like($r->header('Content-Type') // '', qr{^text/css}, 'only the .zst exists: Content-Type from the name');
ok($r->{body} eq $zcss, 'only the .zst exists: the .zst');
$r = $s->get('/only/g.css');
is($r->{code}, 404, 'only the .zst exists, no zstd: 404');
like($r->header('Vary') // '', qr/Accept-Encoding/, 'only the .zst exists, no zstd: the 404 has Vary');
$r = $s->get('/onlyerr/g.css');
is($r->{code} . ' ' . $r->{body}, "404 custom 404\n", 'only the .zst exists, ErrorDocument: its page');
like($r->header('Vary') // '', qr/Accept-Encoding/, 'only the .zst exists, ErrorDocument: Vary');

$r = $s->get('/cgi/x.cgi', headers => $zstd);
is($r->{body}, "cgi output\n", 'CGI with a .zst: the CGI runs');
$r = $s->get('/enc/f.txt.gz', headers => $zstd);
is($r->header('Content-Encoding'), 'gzip', 'original already has a Content-Encoding: kept');
is($r->{body}, "not really gzip\n", 'original already has a Content-Encoding: the original');

$r = $s->get('/rw/alias.html', headers => $zstd);
ok($r->{body} eq $zst, 'server RewriteRule to a file with a .zst: the .zst');
$r = $s->get('/rwd/alias.html', headers => $zstd);
ok($r->{body} eq $zst, 'per-directory RewriteRule to a file with a .zst: the .zst');
$r = $s->get('/mv/page', headers => $zstd);
like($r->header('Content-Type') // '', qr{^text/html}, 'MultiViews: Content-Type of page.html');
ok($r->{body} eq $zst, 'MultiViews: page.html.zst');

$r = $s->get('/ssi/page.shtml', headers => $zstd);
is($r->{body}, "before\nincluded\n\nafter\n", 'SSI include of a file with a .zst: the original is included');

$r = $s->get('/ht/f.html', headers => $zstd);
ok($r->{body} eq $zst, '.htaccess with AllowOverride FileInfo: the .zst');
is($s->get('/htno/f.html', headers => $zstd)->{code}, 500, '.htaccess without FileInfo: 500');
$r = $s->get('/files/fx.html', headers => $zstd);
ok($r->{body} eq $zst, 'Files section: the .zst');
$r = $s->get('/files/fy.html', headers => $zstd);
ok($r->{body} eq $text, 'outside the Files section: the original');
$s->stop;

$s = start_httpd(
    files => { 'index.html' => $text, 'index.html.zst' => $zst },
    conf => "ZstdStatic On\nDirectoryIndex index.html\n",
);
$r = $s->get('/', headers => $zstd);
is($r->header('Content-Encoding'), 'zstd', '/ with DirectoryIndex: zstd');
like($r->header('Content-Type') // '', qr{^text/html}, '/ with DirectoryIndex: Content-Type of index.html');
ok($r->{body} eq $zst, '/ with DirectoryIndex: index.html.zst');
$s->stop;

for my $c (["ZstdStatic On\n", 'server config'],
           ["<VirtualHost 127.0.0.1:__PORT__>\nZstdStatic Always\n</VirtualHost>\n", 'virtual host'],
           ["<Location /x>\nZstdStatic Off\n</Location>\n", 'Location']) {
    my ($rc, $out) = config_test(conf => $c->[0]);
    is($rc, 0, "ZstdStatic in $c->[1]") or diag($out);
}
my ($rc, $out) = config_test(conf => "ZstdStatic maybe\n");
isnt($rc, 0, 'ZstdStatic maybe is rejected');
like($out, qr/ZstdStatic accepts only 'Off', 'On' and 'Always'/, 'ZstdStatic maybe: message');

done_testing();
