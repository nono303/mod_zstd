# ZstdContextCache: idle compression contexts kept for responses without
# Content-Length, up to a number of them, and reused as if new.
#
# A prefork child serves one response at a time, so it never holds more
# than one context. Where a check needs two responses in one child at once,
# prefork runs a form that checks the same in each child, and tells the
# children apart by the [pid N] of each trace line. Checks that need the
# next response in the same child run on one child.

use strict;
use warnings;

use Test::More;
use Cwd qw(realpath);
use Digest::SHA qw(sha256_hex);
use File::Basename ();
use File::Temp qw(tempdir);
use MIME::Base64 qw(encode_base64);
use POSIX ();
use Time::HiRes qw(sleep time);
use ZstdTest;

plan skip_all => 'needs /proc' unless -r "/proc/$$/status";

# The ZSTD_VERSION_NUMBER of the zstd.h the module was built with
my $built = $ENV{ZT_ZSTD_BUILD_VERSION};
if (!$built) {
    ($built) = `printf '#include <zstd.h>\\nZSTD_VERSION_NUMBER\\n' | cc -E -P - 2>/dev/null` =~ /^(\d+)\s*$/m;
}
die "cannot tell which zstd.h the module was built with\n" unless $built;
my $cc = system('cc --version >/dev/null 2>&1') == 0;
my $mod = File::Basename::basename($ENV{ZT_MOD_ZSTD});

my $tmp = $ENV{ZT_TMP} || File::Spec->tmpdir;
my $dir = realpath(tempdir('ccd-XXXXXXXX', DIR => $tmp, CLEANUP => 1));
my $dict = gen_text(100_000, 61);
my $hex = sha256_hex($dict);
my $dict_file = "$dir/site-$hex.dict";
write_file($dict_file, $dict);
my @dcz = ('Accept-Encoding: dcz, zstd',
           'Available-Dictionary: :' . encode_base64(pack('H*', $hex), '') . ':');
my @zstd = ('Accept-Encoding: zstd');
my $zerr = qr/\[zstd:(?:warn|error|crit|alert|emerg)\]/;

my $page = substr($dict, 10_000, 30_000) . gen_text(10_000, 62);

# SSI pages have no Content-Length, and with EnableMMAP Off the filter gets
# them in 8000-byte buckets, so libzstd does not learn their size either.
my $common = <<'CONF';
SetOutputFilter ZSTD_COMPRESS
AddOutputFilter INCLUDES .shtml
EnableMMAP Off
<Directory "__ROOT__/htdocs">
    Options +Includes
</Directory>
CONF

# slow.cgi?PAUSE,N writes p.shtml in N parts, PAUSE seconds apart.
# slow.cgi?PAUSE,N,GATE,AT first creates gates/GATE.PID, then waits up to 20
# s for gates/GATE before part AT, or before its header for AT 0. The filter
# takes its context when the header arrives.
my $slow = <<'CGI';
$| = 1;
my ($pause, $n, $gate, $at) = split(/,/, $ENV{QUERY_STRING});
open(my $f, '<:raw', "$ENV{DOCUMENT_ROOT}/p.shtml") or die;
local $/;
my $page = <$f>;
$gate &&= "$ENV{DOCUMENT_ROOT}/../gates/$gate";
if ($gate) {
    open(my $m, '>', "$gate.$$") or die;
    close($m);
}
my $wait = sub {
    my $deadline = time + 20;
    select(undef, undef, undef, 0.02) until -e $gate || time > $deadline;
};
$wait->() if $gate && $at == 0;
print "Content-Type: text/html\r\n\r\n";
my $part = int(length($page) / $n) + 1;
for my $i (0 .. $n - 1) {
    $wait->() if $gate && $at > 0 && $i == $at;
    print substr($page, $i * $part, $part);
    select(undef, undef, undef, $pause);
}
CGI

my %files = ('p.shtml' => $page, 'cb/p.shtml' => $page, 'f.html' => $page);

sub server {
    my ($conf, %opt) = @_;
    return start_httpd(modules => ['include'], loglevel => 'info zstd:trace1',
                       files => \%files, scripts => { 'slow.cgi' => $slow },
                       prepare => sub { mkdir("$_[0]/gates") },
                       conf => $common . $conf, %opt);
}

# What the cache did after offset $from of the error log: "reused SIZE IDLE",
# "kept SIZE IDLE" or "freed SIZE IDLE" for each event.
sub events {
    my ($s, $from) = @_;
    return map { "$_->[1] $_->[2] $_->[3]" } $s->cache_events($from);
}

# The events after $from, as "WHAT IDLE" lists by child.
sub by_child {
    my ($s, $from) = @_;
    my %e;
    push @{$e{$_->[0]}}, "$_->[1] $_->[3]" for $s->cache_events($from);
    return %e;
}

# The events after $from once there are $n of them, or after 20 seconds.
sub events_until {
    my ($s, $from, $n) = @_;
    my $deadline = time + 20;
    my @e;
    while (1) {
        @e = events($s, $from);
        last if @e >= $n || time > $deadline;
        sleep(0.05);
    }
    return @e;
}

# The threads of all MPM children, once their number holds for 0.2 s.
sub tasks {
    my ($s) = @_;
    my $deadline = time + 20;
    my ($n, $last);
    while (1) {
        my @kids = $s->children;
        die "no MPM child\n" unless @kids;
        $n = 0;
        $n += scalar(my @t = glob("/proc/$_/task/*")) for @kids;
        last if ($last && $n == $last) || time > $deadline;
        $last = $n;
        sleep(0.2);
    }
    return $n;
}

# Wait up to 20 s for $cond to hold. Returns whether it did.
sub until_true {
    my ($cond) = @_;
    my $deadline = time + 20;
    until ($cond->()) {
        return 0 if time > $deadline;
        sleep(0.05);
    }
    return 1;
}

sub open_gate { write_file($_[0]->root . "/gates/$_[1]", '') }

# The CGIs waiting at or past gate $name.
sub at_gate { scalar(my @m = glob($_[0]->root . "/gates/$_[1].*")) }

sub workers {
    my ($s) = @_;
    my ($wk) = $s->error_log =~ /mod_zstd cl:-?\d+, wk:(\d+)/;
    return $wk;
}

# Send each request from its own process, after its delay in seconds, and
# return the responses in order as [code, Content-Encoding, body]. A code
# ref as the last argument runs while they are on their way.
sub parallel {
    my ($s, @reqs) = @_;
    my $during = ref($reqs[-1]) eq 'CODE' ? pop(@reqs) : undef;
    my $d = tempdir('par-XXXXXXXX', DIR => $s->root, CLEANUP => 0);
    my @pids;
    for my $i (0 .. $#reqs) {
        my ($path, $headers, $delay) = @{$reqs[$i]};
        my $pid = fork() // die "fork: $!";
        if (!$pid) {
            sleep($delay) if $delay;
            my $r = $s->get($path, headers => $headers);
            write_file("$d/$i", "$r->{code} " . ($r->header('Content-Encoding') // 'identity')
                                . "\n$r->{body}");
            File::Temp::cleanup();
            POSIX::_exit(0);
        }
        push @pids, $pid;
    }
    $during->() if $during;
    waitpid($_, 0) for @pids;
    my @out;
    for my $i (0 .. $#reqs) {
        my ($head, $body) = split(/\n/, -e "$d/$i" ? read_file("$d/$i") : "0 none\n", 2);
        push @out, [split(/ /, $head), $body];
    }
    return @out;
}

# Two responses on slow.cgi at once, through gates NAME1 and NAME2 and with
# the headers given for each: once both have a context, the first ends, and
# once its context is kept the second ends. Under prefork they run in two
# children. $base is the thread count with no context.
sub two_kept {
    my ($s, $base, $name, $h1, $h2) = @_;
    my $from = length($s->error_log);
    my $wk = workers($s);
    parallel($s, ["/slow.cgi?0.02,3,${name}1,1", $h1], ["/slow.cgi?0.02,3,${name}2,1", $h2], sub {
        until_true(sub { tasks($s) - $base >= 2 * $wk });
        open_gate($s, "${name}1");
        events_until($s, $from, 1);
        open_gate($s, "${name}2");
    });
    return $s->cache_events($from);
}

# 8 responses on slow.cgi at once through gate $name, each with headers from
# @h in turn. Under prefork each of the 8 children serves one of them.
sub eight {
    my ($s, $name, @h) = @_;
    return parallel($s, (map { ["/slow.cgi?0.02,3,$name,1", $h[$_ % @h]] } 0 .. 7), sub {
        until_true(sub { at_gate($s, $name) >= 8 });
        open_gate($s, $name);
    });
}

# The directive. The largest count is that of the module's size_t.
my $elf = do { open(my $fh, '<:raw', $ENV{ZT_MOD_ZSTD}) or die "$ENV{ZT_MOD_ZSTD}: $!"; local $/ = \5; <$fh> };
my ($max, $over) = ord(substr($elf, 4, 1)) == 2 ? ('18446744073709551615', '18446744073709551616')
                                                : ('4294967295', '4294967296');
for my $ok ('0', '1', '2', '16', '010', $max) {
    my ($rc, $out) = config_test(conf => "ZstdContextCache $ok\n");
    $out =~ s/^Syntax OK\n//m;
    ok($rc == 0 && $out eq '', "ZstdContextCache $ok is accepted") or diag($out);
}
for my $bad ('1K', '64M', '2x', '+1', '-1', '-0', ' 1', '1 ', '1 2', 'abc', '1.5', '0x10', $over) {
    my ($rc, $out) = config_test(conf => "ZstdContextCache \"$bad\"\n");
    isnt($rc, 0, "ZstdContextCache '$bad' is refused");
    like($out, qr/ZstdContextCache must be a number of contexts, 0 or more, not '\Q$bad\E'/,
         "ZstdContextCache '$bad': message");
}
my ($rc, $out) = config_test(conf => "<VirtualHost 127.0.0.1:__PORT__>\n    ZstdContextCache 2\n</VirtualHost>\n");
isnt($rc, 0, 'ZstdContextCache in a virtual host is refused');
like($out, qr/ZstdContextCache cannot occur within <VirtualHost> section/, 'ZstdContextCache in a virtual host: message');
($rc, $out) = config_test(conf => "<Location />\n    ZstdContextCache 2\n</Location>\n");
isnt($rc, 0, 'ZstdContextCache in a Location is refused');
like($out, qr/ZstdContextCache not allowed (?:here|in <Location> context)/, 'ZstdContextCache in a Location: message');

# Off by default and with 0: every context is freed with its worker threads.
for my $c (['', 'without ZstdContextCache'], ["ZstdContextCache 0\n", 'ZstdContextCache 0']) {
    my ($line, $name) = @$c;
    my $s = server($line, one_child => 1);
    my $base = tasks($s);
    for my $i (1, 2) {
        my $r = $s->stream_get('/p.shtml', headers => \@zstd);
        is(zstd_decode($r->{body}), $page, "$name, response $i: decodes");
        is(tasks($s), $base, "$name, response $i: no worker thread is left");
    }
    is_deeply([events($s)], [], "$name: no context is kept or reused");
    $s->stop;
}

# On: a response without Content-Length keeps its context and the next one
# reuses it. A response with Content-Length leaves the cache alone.
my $s = server("ZstdContextCache 1\n", one_child => 1);
my $wk = workers($s);
my $base = tasks($s);
my $r = $s->stream_get('/p.shtml', headers => \@zstd);
my $first = $r->{body};
is(zstd_decode($first), $page, 'first response decodes');
my ($frame) = zstd_frames($first);
ok(!defined $frame->{content_size}, 'first response: libzstd did not know the size');
my @e = events($s);
my ($size) = @e == 1 && $e[0] =~ /^kept (\d+) 1$/ ? ($1) : (0);
ok($size > 0, "first response: its new context of $size bytes is kept") or diag(explain(\@e));
is(tasks($s) - $base, $wk, "first response: the kept context keeps its $wk worker threads");

my $from = length($s->error_log);
$r = $s->stream_get('/p.shtml', headers => \@zstd);
ok($r->{body} eq $first, 'second response: the same bytes as the first');
is_deeply([events($s, $from)], ["reused $size 0", "kept $size 1"],
          'second response: reuses the context, then keeps it again');
is(tasks($s) - $base, $wk, 'second response: no new worker threads');

$from = length($s->error_log);
$r = $s->stream_get('/f.html', headers => \@zstd);
is(zstd_decode($r->{body}), $page, 'response with Content-Length decodes');
($frame) = zstd_frames($r->{body});
is($frame->{content_size}, length($page), 'response with Content-Length: pledged');
is_deeply([events($s, $from)], [], 'response with Content-Length: neither reuses nor keeps a context');

$from = length($s->error_log);
$r = $s->stream_get('/p.shtml', headers => \@zstd);
ok($r->{body} eq $first, 'response after it: the same bytes as the first');
is_deeply([events($s, $from)], ["reused $size 0", "kept $size 1"],
          'response after it: reuses the same context');

$from = length($s->error_log);
$r = $s->get('/slow.cgi?0.05,4', headers => \@zstd);
is(zstd_decode($r->{body}), $page, 'CGI response decodes');
@e = events($s, $from);
ok(@e == 2 && $e[0] eq "reused $size 0" && $e[1] =~ /^kept \d+ 1$/, 'CGI response: reuses the context and keeps it')
    or diag(explain(\@e));
$s->stop;

# With N set to 1 and 2, of four responses at once the first N back are kept
# and the rest freed, which leaves N idle with their worker threads. Each
# holds at a gate until all four have a context. A line is logged after the
# lock, so the lines can come in another order. Under prefork the four run
# in four children, and each keeps its context whatever N is.
for my $n (1, 2) {
    $s = server("ZstdContextCache $n\nZstdCompressionLevel 3\n");
    $base = tasks($s);
    my @rs = parallel($s, (map { ['/slow.cgi?0.02,3,q,1', \@zstd] } 1 .. 4), sub {
        until_true(sub { tasks($s) - $base >= 4 * $wk });
        open_gate($s, 'q');
    });
    ok(!grep({ (zstd_decode($_->[2] // '') // '') ne $page } @rs), "ZstdContextCache $n, four responses at once: all decode");
    @e = events_until($s, 0, 4);
    if ($s->mpm eq 'prefork') {
        my %c = by_child($s);
        is_deeply([map { "@{$c{$_}}" } sort keys %c], [('kept 1') x 4],
                  "ZstdContextCache $n, four responses at once in four children: each keeps its context, 1 idle")
            or diag(explain(\%c));
        is(tasks($s) - $base, 4 * $wk, "ZstdContextCache $n, four responses at once in four children: they hold 4 x $wk more threads");
    }
    else {
        is_deeply([sort map { /^(\w+) \d+ (\d+)$/ ? "$1 $2" : $_ } @e],
                  [("freed $n") x (4 - $n), map { "kept $_" } 1 .. $n],
                  "ZstdContextCache $n, four responses at once: $n kept, the rest freed");
        is(tasks($s) - $base, $n * $wk, "ZstdContextCache $n, four responses at once: $n idle keep their worker threads");
    }
    $s->stop;
}

# The last context kept is the first reused, which only event and worker
# check. Gates set the order: a level 15 and a level 3 response take a
# context each, level 15 ends first, and level 3 once level 15's context is
# kept. Then a level 3 response takes a context, and a level 15 one starts
# only after that. Under prefork the first two run in two children and each
# keeps its own. Of 8 responses at once, one in each child, those two
# children then reuse the context each kept, at the size it was kept at.
$s = server(<<'CONF');
ZstdContextCache 2
<VirtualHost 127.0.0.1:__PORT__>
    ServerName l3.test
    ZstdCompressionLevel 3
</VirtualHost>
<VirtualHost 127.0.0.1:__PORT__>
    ServerName l15.test
    ZstdCompressionLevel 15
</VirtualHost>
CONF
my $pf = $s->mpm eq 'prefork';
my @l3 = ('Host: l3.test', @zstd);
my @l15 = ('Host: l15.test', @zstd);
my @c = two_kept($s, tasks($s), 'a', \@l15, \@l3);
my ($p15, $s15) = @c == 2 ? @{$c[0]}[0, 2] : (0, 0);
my ($p3, $s3) = @c == 2 ? @{$c[1]}[0, 2] : (0, 0);
is_deeply([map { "$_->[1] $_->[3]" } @c], $pf ? ['kept 1', 'kept 1'] : ['kept 1', 'kept 2'],
          'level 15 back first, then level 3: both kept' . ($pf ? ', each by its child' : ''))
    or diag(explain(\@c));
ok($s15 > 0 && $s3 > 0 && $s15 != $s3 && ($pf ? $p15 != $p3 : $p15 == $p3),
   'level 15 and level 3: two sizes' . ($pf ? ', two children' : '')) or diag(explain(\@c));
$from = length($s->error_log);
if ($pf) {
    eight($s, 'c', \@l3, \@l15);
    @e = map { "$_->[0] $_->[1] $_->[2] $_->[3]" } grep { $_->[1] eq 'reused' } $s->cache_events($from);
    is_deeply([sort @e], [sort "$p3 reused $s3 0", "$p15 reused $s15 0"],
              '8 responses at once, one in each child: the child that kept level 3 reuses it, and so does the one that kept level 15');
}
else {
    parallel($s, ['/slow.cgi?0.02,3,c1,1', \@l3], ['/slow.cgi?0.02,3,c2,0', \@l15], sub {
        events_until($s, $from, 1);
        open_gate($s, 'c2');
        events_until($s, $from, 2);
        open_gate($s, 'c1');
    });
    @e = grep { /^reused/ } events_until($s, $from, 4);
    is_deeply(\@e, ["reused $s3 1", "reused $s15 0"],
              'the next two responses reuse the level 3 context, then the level 15 one');
}
$s->stop;

# A reused context compresses as a new one: level, window, hash and chain
# logs, checksum, target block size and the dcz CDict all come from the
# response, across virtual hosts. References come from a server without
# the cache.
my $hosts = <<"CONF";
<VirtualHost 127.0.0.1:__PORT__>
    ServerName l3.test
    ZstdCompressionLevel 3
</VirtualHost>
<VirtualHost 127.0.0.1:__PORT__>
    ServerName l22.test
    ZstdCompressionLevel 22
</VirtualHost>
<VirtualHost 127.0.0.1:__PORT__>
    ServerName dcz.test
    ZstdCompressionLevel 3
    ZstdDczDictionary $dict_file
</VirtualHost>
CONF
$hosts .= "<Location /cb/>\n    ZstdTargetCBlockSize 2048\n</Location>\n" if $built >= 10506;
my %case = (
    l3 => ['/p.shtml', ['Host: l3.test', @zstd], 'zstd'],
    l22 => ['/p.shtml', ['Host: l22.test', @zstd], 'zstd'],
    dcz => ['/p.shtml', ['Host: dcz.test', @dcz], 'dcz'],
    dczhost => ['/p.shtml', ['Host: dcz.test', @zstd], 'zstd'],
);
$case{cb} = ['/cb/p.shtml', ['Host: l3.test', @zstd], 'zstd'] if $built >= 10506;
my @cases = sort keys %case;

sub fetch {
    my ($srv, $c) = @_;
    my ($path, $headers, $coding) = @{$case{$c}};
    my $res = $srv->get($path, headers => $headers);
    my $got = $res->header('Content-Encoding') // 'identity';
    return "$c: Content-Encoding $got" if $got ne $coding;
    my $plain = $coding eq 'dcz' ? zstd_decode(substr($res->{body}, 40), $dict_file)
                                 : zstd_decode($res->{body});
    return "$c: does not decode: $@" if !defined $plain;
    return "$c: decodes to something else" if $plain ne $page;
    return $res->{body};
}

# fetch for a body saved in a file
sub fetch_file {
    my ($c, $file) = @_;
    my $body = -e $file ? read_file($file) : '';
    my $plain = $case{$c}[2] eq 'dcz' ? zstd_decode(substr($body, 40), $dict_file)
                                      : zstd_decode($body);
    return "$c: does not decode: $@" if !defined $plain;
    return "$c: decodes to something else" if $plain ne $page;
    return $body;
}

my $s0 = server($hosts);
my %ref = map { ($_ => fetch($s0, $_)) } @cases;
$s0->stop;
my ($w3) = zstd_frames($ref{l3});
my ($w22) = zstd_frames($ref{l22});
ok($w3->{window} < $w22->{window} && !$w3->{checksum},
   "references: level 3 has a smaller window than level 22 ($w3->{window}, $w22->{window}) and no checksum");

$s = server("ZstdContextCache 1\n" . $hosts, one_child => 1);
my (@bad, $n);
for my $x (@cases) {
    for my $y (@cases) {
        next if $x eq $y;
        for my $c ($x, $y) {
            my $body = fetch($s, $c);
            $n++;
            push @bad, "$c after $x: " . (length($body) < 200 ? $body : 'other bytes') if $body ne $ref{$c};
        }
    }
}
is_deeply(\@bad, [], "each of @cases after each other one: the bytes of a new context")
    or diag(join("\n", @bad));
is(scalar(grep { /^reused/ } events($s)), $n - 1, "every one of $n responses after the first reused the context");
unlike($s->error_log, $zerr, 'no mod_zstd error');
$s->stop;

# Responses at once over separate connections, h2c ones when ZT_H2C is set,
# and multiplexed on one h2c connection.
$case{slow} = ['/slow.cgi?0.02,4', ['Host: l3.test', @zstd], 'zstd'];
$case{static} = ['/f.html', ['Host: l3.test', @zstd], 'zstd'];
my @mix = grep { $_ ne 'l22' } @cases, 'slow', 'static';
$s0 = server($hosts);
$ref{static} = fetch($s0, 'static');
$s0->stop;
$ref{slow} = '';

# Compare a body with its reference, or only decode it for slow.cgi, whose
# frame ends its blocks where the pauses fall.
sub check {
    my ($c, $body) = @_;
    return () if $c eq 'slow' ? index($body, "$c: ") != 0 : $body eq $ref{$c};
    return (index($body, "$c: ") == 0 ? $body : "$c: other bytes");
}

$s = server("ZstdContextCache 4\n" . $hosts);
my $d = tempdir('burst-XXXXXXXX', DIR => $s->root, CLEANUP => 0);
my @pids;
for my $p (1 .. 8) {
    my $pid = fork() // die "fork: $!";
    if (!$pid) {
        my @out = map { check($mix[($_ + $p) % @mix], fetch($s, $mix[($_ + $p) % @mix])) } 1 .. 12;
        write_file("$d/$p", join("\n", 'done', @out));
        File::Temp::cleanup();
        POSIX::_exit(0);
    }
    push @pids, $pid;
}
waitpid($_, 0) for @pids;
@bad = map { my $t = -e "$d/$_" ? read_file("$d/$_") : ''; $t =~ s/^done\n?// ? split(/\n/, $t) : ("process $_ did not finish") } 1 .. 8;
is_deeply(\@bad, [], "8 clients at once, 12 responses each of @mix: the bytes of a new context")
    or diag(join("\n", @bad));
@e = events($s);
ok(scalar(grep { /^reused/ } @e) > 0, '8 clients at once: contexts are reused');
my $most = $s->mpm eq 'prefork' ? 1 : 4;
ok(!grep({ /(\d+)$/ && $1 > $most } @e), "8 clients at once: never more than $most idle in a child");
unlike($s->error_log, $zerr, '8 clients at once: no mod_zstd error');
$s->stop;

$s = server("ZstdContextCache 4\n" . $hosts, h2c => 1, mpm => h2c_mpm());
$d = tempdir('mux-XXXXXXXX', DIR => $s->root, CLEANUP => 0);
my @order = map { $mix[$_ % @mix] } 0 .. 31;
my @cmd = ('curl', '-sS', '-Z', '--parallel-max', '8');
for my $i (0 .. $#order) {
    my ($path, $headers) = @{$case{$order[$i]}};
    push @cmd, '--next' if $i;
    push @cmd, '--http2-prior-knowledge', '-o', "$d/$i", '-w', '%{http_version} %{num_connects}\n';
    push @cmd, '-H', $_ for @$headers;
    push @cmd, $s->url($path);
}
my $w = do { open(my $fh, '-|', @cmd) or die "curl: $!"; local $/; <$fh> };
is(scalar(() = $w =~ /^2 /mg), scalar(@order), 'one curl, 32 multiplexed h2c streams: all HTTP/2');
ok(scalar(() = $w =~ / 0$/mg) > 0, 'one curl, 32 multiplexed h2c streams: connections are shared');
@bad = map { check($order[$_], fetch_file($order[$_], "$d/$_")) } 0 .. $#order;
is_deeply(\@bad, [], 'one curl, 32 multiplexed h2c streams: the bytes of a new context')
    or diag(join("\n", @bad));
@e = events($s);
ok(scalar(grep { /^reused/ } @e) > 0, 'multiplexed h2c streams: contexts are reused');
ok(!grep({ /(\d+)$/ && $1 > 4 } @e), 'multiplexed h2c streams: never more than 4 idle');
unlike($s->error_log, $zerr, 'multiplexed h2c streams: no mod_zstd error');
$s->stop;

# A response that fails mid-way returns a context the next one can use:
# here the client goes away, and libzstd fails.
$s = server("ZstdContextCache 1\n", one_child => 1);
$first = $s->get('/p.shtml', headers => \@zstd)->{body};
$from = length($s->error_log);
$r = $s->stream_get('/slow.cgi?0.2,10', headers => \@zstd, abort => 1);
@e = events_until($s, $from, 2);
like($e[1] // '', qr/^kept \d+ 1$/, 'client gone mid-way: the context is kept') or diag(explain(\@e));
unlike(substr($s->error_log, $from), qr{GET /slow\.cgi\S* HTTP/1\.1 \[c:},
       'client gone mid-way: the frame never ended');
$from = length($s->error_log);
$r = $s->get('/p.shtml', headers => \@zstd);
ok($r->{body} eq $first, 'after the client went away: the next response is as before');
like((events($s, $from))[0] // '', qr/^reused /, 'after the client went away: it reused the context');
unlike(substr($s->error_log, $from), $zerr, 'after the client went away: no mod_zstd error');
$s->stop;

SKIP: {
    skip 'no C compiler for the libzstd and APR stand-ins', 16 unless $cc;

    my $fail = preload('fail', <<'C');
#define _GNU_SOURCE
#include <dlfcn.h>
#include <string.h>
#include <stddef.h>
typedef struct { const void *src; size_t size; size_t pos; } in_t;
size_t ZSTD_compressStream2(void *cctx, void *out, in_t *in, int end) {
    size_t (*real)(void *, void *, in_t *, int) =
        (size_t (*)(void *, void *, in_t *, int)) dlsym(RTLD_NEXT, "ZSTD_compressStream2");
    if (in && in->size > in->pos
        && memmem((const char *) in->src + in->pos, in->size - in->pos, "FAILHERE", 8)) {
        return (size_t) -1;
    }
    return real(cctx, out, in, end);
}
C
    $files{'bad.shtml'} = gen_text(20_000, 63) . 'FAILHERE' . gen_text(20_000, 64);
    $s = server("ZstdContextCache 1\n", one_child => 1, env => { LD_PRELOAD => $fail });
    $first = $s->get('/p.shtml', headers => \@zstd)->{body};
    is(zstd_decode($first), $page, 'libzstd fails mid-way: a response before it decodes');
    $from = length($s->error_log);
    $r = $s->get('/bad.shtml', headers => \@zstd);
    like($s->error_log_until(qr/AH30305/), qr/AH30305: Error while processing bucket/,
         'libzstd fails mid-way: the error is logged');
    @e = events_until($s, $from, 2);
    like($e[1] // '', qr/^kept \d+ 1$/, 'libzstd fails mid-way: the context is kept') or diag(explain(\@e));
    $from = length($s->error_log);
    $r = $s->get('/p.shtml', headers => \@zstd);
    ok($r->{body} eq $first, 'after libzstd failed: the next response is as before');
    like((events($s, $from))[0] // '', qr/^reused /, 'after libzstd failed: it reused the context');
    unlike(substr($s->error_log, $from), $zerr, 'after libzstd failed: no mod_zstd error');
    $s->stop;
    delete $files{'bad.shtml'};

    # A context that libzstd cannot reset is freed, while a file exists.
    # Under prefork, where a child holds one context at most, 8 responses at
    # once, one in each child, find one idle in each of two children.
    my $flag = "$dir/noreset";
    my $noreset = preload('noreset', <<'C');
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stddef.h>
#include <stdlib.h>
#include <unistd.h>
size_t ZSTD_CCtx_reset(void *cctx, int reset) {
    size_t (*real)(void *, int) = (size_t (*)(void *, int)) dlsym(RTLD_NEXT, "ZSTD_CCtx_reset");
    if (access(getenv("ZT_NORESET"), F_OK) == 0) {
        return (size_t) -1;
    }
    return real(cctx, reset);
}
C
    write_file($flag, '');
    $s = server("ZstdContextCache 2\n", env => { LD_PRELOAD => $noreset, ZT_NORESET => $flag });
    $base = tasks($s);
    my @bodies = map { $s->stream_get('/p.shtml', headers => \@zstd)->{body} } 1, 2;
    ok((zstd_decode($bodies[0]) // '') eq $page && (zstd_decode($bodies[1]) // '') eq $page,
       'reset fails: both responses decode');
    @e = events($s);
    ok(@e == 2 && !grep({ !/^freed \d+ 0$/ } @e), 'reset fails: each context is freed') or diag(explain(\@e));
    is(tasks($s), $base, 'reset fails: no worker thread is left');
    unlink($flag);
    $from = length($s->error_log);
    @c = two_kept($s, $base, 'r', \@zstd, \@zstd);
    write_file($flag, '');
    my $from2 = length($s->error_log);
    if ($s->mpm eq 'prefork') {
        my @rs = eight($s, 'f', \@zstd);
        ok(!grep({ (zstd_decode($_->[2] // '') // '') ne $page } @rs), 'reset fails with one idle in each of two children: 8 responses at once decode');
        my %kept = map { $_->[0] => 1 } @c;
        my %by = by_child($s, $from2);
        is_deeply([sort map { ($kept{$_} ? 'kept one: ' : 'kept none: ') . "@{$by{$_}}" } keys %by],
                  [('kept none: freed 0') x 6, ('kept one: reused 0 freed 0') x 2],
                  'reset fails with one idle in each of two children: each frees it and holds none')
            or diag(explain(\@c, \%by));
    }
    else {
        $r = $s->get('/p.shtml', headers => \@zstd);
        is(zstd_decode($r->{body}), $page, 'reset fails with two idle: the response decodes');
        is_deeply([map { /^(\w+) \d+ (\d+)$/ ? "$1 $2" : $_ } events_until($s, $from, 4)],
                  ['kept 1', 'kept 2', 'reused 1', 'freed 1'],
                  'reset fails with two idle: the context is freed and one stays idle');
    }
    $s->stop;

    # Each child frees the contexts it holds idle when it exits, once each.
    # The counter counts frees from the module at ZT_MOD_ZSTD, whatever its
    # file name.
    my $freelog = "$dir/frees";
    $s = server("ZstdContextCache 2\n", env => { free_counter($freelog) });
    @c = two_kept($s, tasks($s), 'x', \@zstd, \@zstd);
    ok(@c == 2 && !grep({ $_->[1] ne 'kept' } @c), 'two contexts kept') or diag(explain(\@c));
    is(-e $freelog ? read_file($freelog) : '', '', 'nothing freed while the children run');
    my %kids = map { $_->[0] => 1 } @c;
    $s->stop;
    my $deadline = time + 10;
    sleep(0.05) while grep({ kill(0, $_) } keys %kids) && time < $deadline;
    my @lines = -e $freelog ? split(/\n/, read_file($freelog)) : ();
    is_deeply([sort @lines], [sort map { $_->[0] } @c], 'each context is freed once, by the child that kept it, when it exits');

    # A prefork child destroys its pool, and with it the cache, from its
    # SIGTERM handler, on the thread that was serving. A stand-in for
    # apr_thread_mutex_unlock sends that SIGTERM once, inside the cache's
    # lock: the child must exit, not wait for the lock it holds.
    my $term = preload('term', <<'C');
#define _GNU_SOURCE
#include <dlfcn.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
int apr_thread_mutex_unlock(void *mutex) {
    int (*real)(void *) = (int (*)(void *)) dlsym(RTLD_NEXT, "apr_thread_mutex_unlock");
    const char *flag = getenv("ZT_TERM"), *mod = getenv("ZT_TERM_MODULE"), *name;
    Dl_info info;
    if (flag && mod && dladdr(__builtin_return_address(0), &info) && info.dli_fname
        && (name = strrchr(info.dli_fname, '/')) && strcmp(name + 1, mod) == 0
        && unlink(flag) == 0) {
        raise(SIGTERM);
    }
    return real(mutex);
}
C
    my $tflag = "$dir/term";
    write_file($tflag, '');
    $s = server("ZstdContextCache 1\n", mpm => 'prefork', one_child => 1, h2c => 0,
                env => { LD_PRELOAD => $term, ZT_TERM => $tflag, ZT_TERM_MODULE => $mod });
    my ($kid) = $s->children;
    $s->stream_get('/p.shtml', headers => \@zstd, timeout => 10);
    ok(!-e $tflag, 'prefork, SIGTERM inside the cache lock: it came');
    $deadline = time + 10;
    sleep(0.05) while kill(0, $kid) && time < $deadline;
    ok(!kill(0, $kid), 'prefork, SIGTERM inside the cache lock: the child exits');
    $s->stop;
}

# libzstd's worker threads take no signal sent to the process. A SIGTERM
# sent by the id of one of them reaches it if it does not block the signal,
# and prefork's handler then hangs the child on that thread. The threads
# the response added are the kept context's.
$s = server("ZstdContextCache 1\n", mpm => 'prefork', one_child => 1, h2c => 0);
my ($kid) = $s->children;
my %old = map { $_ => 1 } map { m{/(\d+)$} } glob("/proc/$kid/task/*");
$s->stream_get('/p.shtml', headers => \@zstd);
my @new = grep { !$old{$_} } map { m{/(\d+)$} } glob("/proc/$kid/task/*");
is(scalar(@new), $wk, "prefork, a kept context: $wk worker threads");
kill('TERM', $new[0]) if @new;
my $deadline = time + 10;
sleep(0.05) while kill(0, $kid) && time < $deadline;
ok(!kill(0, $kid), 'prefork, SIGTERM sent by the id of a libzstd worker thread: the child exits');
$s->stop;

done_testing();
