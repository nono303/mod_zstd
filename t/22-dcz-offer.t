# dcz: the Link header that offers the dictionary.

use strict;
use warnings;

use Test::More;
use Cwd qw(realpath);
use Digest::SHA qw(sha256_hex);
use File::Temp qw(tempdir);
use MIME::Base64 qw(encode_base64);
use ZstdTest;

my $tmp = $ENV{ZT_TMP} || File::Spec->tmpdir;
my $dir = realpath(tempdir('dczo-XXXXXXXX', DIR => $tmp, CLEANUP => 1));

my $dict = gen_text(100_000, 81);
my $hex = sha256_hex($dict);
my $HEX = uc $hex;
write_file("$dir/site-$hex.dict", $dict);
write_file("$dir/upper-$HEX.dict", $dict);
my $ad = ':' . encode_base64(pack('H*', $hex), '') . ':';
my $link = '</zstd-dcz-dictionary?h=' . substr($hex, 0, 16) . '>; rel="compression-dictionary"';
my $page = gen_text(20_000, 82);

my $zst = do {
    my $d = tempdir('zst-XXXXXXXX', DIR => $tmp, CLEANUP => 1);
    write_file("$d/p", $page);
    system('zstd', '-q', '-f', '-o', "$d/p.zst", "$d/p") == 0 or die "zstd failed";
    read_file("$d/p.zst");
};

my $s = start_httpd(
    modules => ['include'],
    files => {
        'page.html' => $page,
        'short.html' => "short\n",
        'data.bin' => $page,
        'static/page.html' => $page,
        'static/page.html.zst' => $zst,
        'srvon/page.html' => $page,
        'nodcz/page.html' => $page,
        'nozstd/page.html' => $page,
        'ssi/page.shtml' => "a\n<!--#include virtual=\"/ssi/inc.html\" -->\nb\n",
        'ssi/inc.html' => "included\n",
    },
    scripts => { 'link.cgi' => "print \"Content-Type: text/html\\r\\nLink: </s.css>; rel=preload\\r\\n\\r\\nbody\\n\";",
                 'nf.cgi' => "print \"Status: 404 Not Found\\r\\nContent-Type: text/html\\r\\n\\r\\nnot here\\n\";" },
    conf => <<"CONF",
ZstdDczDictionary $dir/site-$hex.dict
<Directory "__ROOT__/htdocs">
    SetOutputFilter ZSTD_COMPRESS
</Directory>
<Files "data.bin">
    SetOutputFilter NONE
</Files>
<Location /short.html>
    ZstdMinLength 1000
</Location>
<Directory "__ROOT__/htdocs/static">
    ZstdStatic On
</Directory>
<Directory "__ROOT__/htdocs/nodcz">
    ZstdDcz Off
</Directory>
<Directory "__ROOT__/htdocs/nozstd">
    SetEnv no-zstd 1
</Directory>
<Directory "__ROOT__/htdocs/ssi">
    Options +Includes
    AddType text/html .shtml
    SetOutputFilter INCLUDES;ZSTD_COMPRESS
</Directory>
<VirtualHost 127.0.0.1:__PORT__>
    ServerName main.test
</VirtualHost>
<VirtualHost 127.0.0.1:__PORT__>
    ServerName uri.test
    ZstdDczDictionaryURI /dcz/dict.bin
</VirtualHost>
<VirtualHost 127.0.0.1:__PORT__>
    ServerName upper.test
    ZstdDczDictionary $dir/upper-$HEX.dict
</VirtualHost>
<VirtualHost 127.0.0.1:__PORT__>
    ServerName srvoff.test
    ZstdDcz Off
    <Directory "__ROOT__/htdocs/srvon">
        ZstdDcz On
    </Directory>
</VirtualHost>
CONF
);


sub links {
    my ($r) = @_;
    return join(' | ', @{$r->{headers}{link} || []}) || 'none';
}

sub get { $s->get($_[0], headers => [@_[1 .. $#_]]) }

my $r = get('/page.html', 'Accept-Encoding: zstd');
is(links($r), $link, 'a zstd response offers the dictionary');
is($r->header('Content-Encoding'), 'zstd', 'it is a zstd response');
is(links(get('/page.html')), $link, 'an identity response offers it too');
is(links(get('/short.html', 'Accept-Encoding: zstd')), $link,
   'a response below ZstdMinLength offers it');
$r = get('/static/page.html', 'Accept-Encoding: zstd');
is(($r->header('Content-Encoding') // '') . ' ' . links($r), "zstd $link",
   'a .zst from ZstdStatic offers it');
$r = $s->get('/page.html', method => 'HEAD', headers => ['Accept-Encoding: zstd']);
is(links($r), $link, 'HEAD offers it');
is(links(get('/page.html', 'Accept-Encoding: zstd', 'Available-Dictionary: :'
             . encode_base64(pack('H*', sha256_hex('other')), '') . ':')),
   $link, 'another hash in Available-Dictionary gets the offer');
$r = get('/page.html', 'Accept-Encoding: zstd, dcz', "Available-Dictionary: $ad");
is(($r->header('Content-Encoding') // '') . ' ' . links($r), "dcz $link",
   'the dictionary\'s hash in Available-Dictionary gets the offer and dcz');
is(links(get('/nozstd/page.html', 'Accept-Encoding: zstd')), $link,
   'a response with no-zstd offers it');
is(links(get('/data.bin', 'Accept-Encoding: zstd')), 'none',
   'a response the filter does not see gets no offer');
$r = get('/nf.cgi', 'Accept-Encoding: zstd');
is($r->{code} . ' ' . ($r->header('Content-Encoding') // 'identity') . ' ' . links($r),
   '404 zstd none', 'a 404 that the filter compresses gets no offer');
my $lm = get('/page.html')->header('Last-Modified');
$r = get('/page.html', 'Accept-Encoding: zstd', "If-Modified-Since: $lm");
is($r->{code} . ' ' . links($r), '304 none', 'a 304 gets no offer');
is(links(get('/srvon/page.html', 'Host: srvoff.test')), 'none',
   'a server that does not serve the dictionary gets no offer');
is(links(get('/page.html', 'Host: uri.test')),
   '</dcz/dict.bin?h=' . substr($hex, 0, 16) . '>; rel="compression-dictionary"',
   'the offer names ZstdDczDictionaryURI');
is(links(get('/page.html', 'Host: upper.test')), $link,
   'an upper case name gets the hash in lower case');
is(links(get('/link.cgi')), "</s.css>; rel=preload | $link",
   'a Link from the script stays, and the offer is added');
$r = get('/ssi/page.shtml');
is(links($r), $link, 'an SSI page offers it once');

is(links(get('/nodcz/page.html', 'Accept-Encoding: zstd')), 'none',
   'ZstdDcz Off gets no offer');
my $n = start_httpd(files => { 'page.html' => $page }, conf => "SetOutputFilter ZSTD_COMPRESS\n");
is(links($n->get('/page.html', headers => ['Accept-Encoding: zstd'])), 'none',
   'without a file there is no offer');

# ZstdDczOffer, in a server of its own so that the tests above run on a
# module without it.
my $o = start_httpd(
    files => { 'page.html' => $page, 'nooffer/page.html' => $page },
    conf => <<"CONF",
ZstdDczDictionary $dir/site-$hex.dict
<Directory "__ROOT__/htdocs">
    SetOutputFilter ZSTD_COMPRESS
</Directory>
<Directory "__ROOT__/htdocs/nooffer">
    ZstdDczOffer Off
</Directory>
<VirtualHost 127.0.0.1:__PORT__>
    ServerName main.test
</VirtualHost>
<VirtualHost 127.0.0.1:__PORT__>
    ServerName serveroffer.test
    ZstdDczOffer Off
</VirtualHost>
CONF
);
is(links($o->get('/nooffer/page.html', headers => ['Accept-Encoding: zstd'])), 'none',
   'ZstdDczOffer Off gets no offer');
is(links($o->get('/page.html', headers => ['Accept-Encoding: zstd'])), $link,
   'ZstdDczOffer Off in one directory leaves the others');
is(links($o->get('/page.html', headers => ['Host: serveroffer.test'])), 'none',
   'ZstdDczOffer Off at server level gets no offer');
is(sha256_hex($o->get('/zstd-dcz-dictionary', headers => ['Host: serveroffer.test'])->{body}),
   $hex, 'ZstdDczOffer Off still serves the dictionary');
$r = $o->get('/page.html', headers => ['Host: serveroffer.test', 'Accept-Encoding: zstd, dcz',
                                       "Available-Dictionary: $ad"]);
is($r->header('Content-Encoding'), 'dcz', 'ZstdDczOffer Off still uses dcz');

done_testing();
