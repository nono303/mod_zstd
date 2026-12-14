# ETag handling (ZstdAlterETag) and 304 responses.

use strict;
use warnings;

use Test::More;
use ZstdTest;

my $text = gen_text(20_000);
my $files = { 'a/f.html' => $text, 'b/f.html' => $text, 'c/f.html' => $text };

my $s = start_httpd(
    files => $files,
    conf  => "SetOutputFilter ZSTD_COMPRESS\n",
);
my $plain = $s->get('/a/f.html');
my $etag = $plain->header('ETag');
like($etag, qr/^"[^"]+"$/, 'identity response has a strong ETag');
(my $zetag = $etag) =~ s/"$/-zstd"/;

my $r = $s->get('/a/f.html', headers => ['Accept-Encoding: zstd']);
is($r->header('Content-Encoding'), 'zstd', 'AddSuffix (default): zstd');
is($r->header('ETag'), $zetag, 'AddSuffix (default): ETag gets -zstd');

my $mtime = $plain->header('Last-Modified');
$r = $s->get('/a/f.html', headers => ['Accept-Encoding: zstd', "If-Modified-Since: $mtime"]);
is($r->{code}, 304, '304 with Accept-Encoding: zstd');
is($r->header('ETag'), $zetag, '304 carries the -zstd ETag');
like($r->header('Vary') // '', qr/Accept-Encoding/, '304 carries Vary');

$r = $s->get('/a/f.html', headers => ["If-Modified-Since: $mtime"]);
is($r->{code}, 304, '304 without Accept-Encoding');
is($r->header('ETag'), $etag, '304 without zstd keeps the ETag');
$s->stop;

$s = start_httpd(
    files => $files,
    conf  => "SetOutputFilter ZSTD_COMPRESS\nZstdAlterETag NoChange\n",
);
$r = $s->get('/b/f.html', headers => ['Accept-Encoding: zstd']);
is($r->header('Content-Encoding'), 'zstd', 'NoChange: zstd');
is($r->header('ETag'), $s->get('/b/f.html')->header('ETag'), 'NoChange: ETag unchanged');
$s->stop;

$s = start_httpd(
    files => $files,
    conf  => "SetOutputFilter ZSTD_COMPRESS\nZstdAlterETag Remove\n",
);
$r = $s->get('/c/f.html', headers => ['Accept-Encoding: zstd']);
is($r->header('Content-Encoding'), 'zstd', 'Remove: zstd');
ok(!defined $r->header('ETag'), 'Remove: no ETag');
ok(defined $s->get('/c/f.html')->header('ETag'), 'Remove: identity response keeps its ETag');

done_testing();
