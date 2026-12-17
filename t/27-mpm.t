# Every MPM in every run, whatever ZT_MPM says: httpd runs the MPM it was
# given, in a process group of its own, serves 8 clients at once, ends the
# responses in flight across a graceful restart and stops without SIGKILL.
# A signal to a test stops the servers it started, and one that is ignored
# when the harness loads stays ignored. stop() kills every process of an
# httpd whose parent is stuck or crashed. ZstdContextCache reuses
# contexts, keeps no more than it may, and frees them when a child exits.

use strict;
use warnings;

use Test::More;
use Fcntl qw(:flock);
use File::Temp qw(tempdir);
use POSIX ();
use Time::HiRes qw(sleep time);
use ZstdTest;

my @mpms = qw(event worker prefork);
my @missing = grep { !ok(-f "$ENV{ZT_MODULES}/mod_mpm_$_.so", "mod_mpm_$_.so is in ZT_MODULES") } @mpms;
if (@missing) {
    done_testing();
    exit;
}

my $tmp = $ENV{ZT_TMP} || File::Spec->tmpdir;
my $dir = tempdir('mpm-XXXXXXXX', DIR => $tmp, CLEANUP => 1);
# The forked tests of the signal check start their servers here. A test
# that dies of the signal cannot remove its server root, so this process
# does.
my $sigtmp = tempdir('sig-XXXXXXXX', DIR => $tmp, CLEANUP => !$ENV{ZT_KEEP});
my $page = gen_text(60_000, 27);
my @ae = ('Accept-Encoding: zstd');

# stream.cgi writes the page in 4 parts, 0.05 s apart. gate.cgi?NAME
# creates gates/NAME.PID, writes half the page, waits up to 20 s for
# gates/NAME, then writes the rest.
my %scripts = (
    'stream.cgi' => <<'CGI',
$| = 1;
open(my $f, '<:raw', "$ENV{DOCUMENT_ROOT}/f.html") or die;
local $/;
my $page = <$f>;
print "Content-Type: text/html\r\n\r\n";
my $part = int(length($page) / 4) + 1;
for my $i (0 .. 3) {
    print substr($page, $i * $part, $part);
    select(undef, undef, undef, 0.05);
}
CGI
    'gate.cgi' => <<'CGI',
$| = 1;
open(my $f, '<:raw', "$ENV{DOCUMENT_ROOT}/f.html") or die;
local $/;
my $page = <$f>;
my $gate = "$ENV{DOCUMENT_ROOT}/../gates/$ENV{QUERY_STRING}";
open(my $m, '>', "$gate.$$") or die;
close($m);
print "Content-Type: text/html\r\n\r\n";
my $half = int(length($page) / 2);
print substr($page, 0, $half);
my $deadline = time + 20;
select(undef, undef, undef, 0.05) until -e $gate || time > $deadline;
print substr($page, $half);
CGI
);

# The backend of /p/ sends its response as it is, and the front compresses
# it. A proxied CGI stream ends with the EOS in a brigade of its own.
# disablereuse frees the child or thread that served the backend request
# as soon as it is done. Level 3 keeps 8 contexts with their worker
# threads in one child well within the address space of a test run under
# ulimit -v.
my $conf = <<'CONF';
SetOutputFilter ZSTD_COMPRESS
ZstdCompressionLevel 3
<Location /b/>
    SetEnv no-zstd 1
</Location>
ProxyPass /p/ http://127.0.0.1:__PORT__/b/ disablereuse=On
CONF

# Under prefork a server never serves h2c, which mod_http2 does not support.
sub server {
    my (%opt) = @_;
    my $m = $opt{mpm} || $ENV{ZT_MPM} || 'event';
    return start_httpd(modules => ['proxy', 'proxy_http'], files => { 'f.html' => $page },
                       scripts => { %scripts, 'b/stream.cgi' => $scripts{'stream.cgi'} },
                       prepare => sub { mkdir("$_[0]/gates") }, conf => $conf,
                       $m eq 'prefork' ? (h2c => 0) : (), %opt);
}

# The process group of a process, or 0 when it is gone.
sub pgrp {
    my ($pid) = @_;
    my $line = -e "/proc/$pid/stat" ? eval { read_file("/proc/$pid/stat") } // '' : '';
    return $line =~ /^\d+ \(.*\) \S \d+ (\d+) / ? $1 : 0;
}

# The processes in process group $g.
sub group {
    my ($g) = @_;
    return grep { pgrp($_) == $g } map { m{^/proc/(\d+)$} } glob('/proc/[0-9]*');
}

sub mpms_named {
    my ($log) = @_;
    my %m = map { $_ => 1 } $log =~ /\[mpm_(\w+):/g;
    return join(' ', sort keys %m);
}

# '' for a 200 zstd response that decodes to the page, else what is wrong.
sub wrong {
    my ($what, $r) = @_;
    my $got = "$r->{code} " . ($r->header('Content-Encoding') // 'identity');
    return "$what: $got" if $got ne '200 zstd';
    my $plain = zstd_decode($r->{body});
    return "$what: does not decode: $@" unless defined $plain;
    return $plain eq $page ? '' : "$what: decodes to something else";
}

# Run $code->($i) in $n processes at once; $during runs while they do.
# Returns what each one returned that is not '', and a line for each that
# did not finish.
sub clients {
    my ($s, $n, $code, $during) = @_;
    my $d = tempdir('cl-XXXXXXXX', DIR => $s->root, CLEANUP => 0);
    my @pids;
    for my $i (1 .. $n) {
        my $pid = fork() // die "fork: $!";
        if (!$pid) {
            my @bad = grep { $_ ne '' } $code->($i);
            write_file("$d/$i", join("\n", 'done', @bad));
            File::Temp::cleanup();
            POSIX::_exit(0);
        }
        push @pids, $pid;
    }
    $during->() if $during;
    waitpid($_, 0) for @pids;
    return map { my $t = -e "$d/$_" ? read_file("$d/$_") : ''; $t =~ s/^done\n?// ? split(/\n/, $t) : ("client $_ did not finish") } 1 .. $n;
}

{
    my $run = $ENV{ZT_MPM} || 'event';
    my $s = server();
    is(mpms_named($s->error_log_until(qr/resuming normal operations/)), $run,
       "without the mpm option a server runs the MPM of ZT_MPM, or event: $run");
    $s->stop;
    my $other = $run eq 'prefork' ? 'event' : 'prefork';
    $s = server(mpm => $other);
    is(mpms_named($s->error_log_until(qr/resuming normal operations/)), $other,
       "start_httpd(mpm => '$other') runs $other whatever ZT_MPM says");
    $s->stop;
    ok(!eval { start_httpd(mpm => 'prefork', h2c => 1); 1 } && $@ =~ /AH10034/,
       'start_httpd(mpm => prefork, h2c => 1) dies: mod_http2 does not support prefork');

    # A process that starts with SIGHUP ignored, as under nohup, loads the
    # harness.
    my $pid = open(my $fh, '-|') // die "fork: $!";
    if (!$pid) {
        $SIG{HUP} = 'IGNORE';
        $SIG{INT} = 'DEFAULT';
        exec($^X, '-I', $INC{'ZstdTest.pm'} =~ s{/[^/]*$}{}r, '-e',
             'use ZstdTest; print "$SIG{HUP} ", ref($SIG{INT})') or POSIX::_exit(127);
    }
    my $got = do { local $/; <$fh> };
    close($fh);
    is($got, 'IGNORE CODE', 'a signal ignored when the harness loads stays ignored, and SIGINT gets the handler');
}

my %signal = (event => [qw(INT QUIT)], worker => [qw(TERM)], prefork => [qw(HUP PIPE)]);
my %signo = (INT => POSIX::SIGINT(), TERM => POSIX::SIGTERM(), HUP => POSIX::SIGHUP(),
             QUIT => POSIX::SIGQUIT(), PIPE => POSIX::SIGPIPE());

for my $m (@mpms) {
    local $ENV{ZT_MPM} = $m;
    my $s = server();
    is(mpms_named($s->error_log_until(qr/resuming normal operations/)), $m, "ZT_MPM=$m: the error log names mpm_$m");
    is(pgrp($s->pid), $s->pid, "$m: httpd leads a process group of its own");

    # Each client gets each of the four twice, starting at a different one.
    # At most 4 self-proxied requests run at once, so they can never hold
    # all 8 children or threads while their backend requests wait.
    my $locks = tempdir('lock-XXXXXXXX', DIR => $s->root, CLEANUP => 0);
    my @steps = (
        sub { wrong('static', $s->get('/f.html', headers => \@ae)) },
        sub { wrong('CGI stream', $s->get('/stream.cgi', headers => \@ae)) },
        sub {
            open(my $fh, '>', "$locks/" . ($_[0] % 4)) or die "lock: $!";
            flock($fh, LOCK_EX) or die "flock: $!";
            my $w = wrong('self-proxied CGI stream', $s->get('/p/stream.cgi', headers => \@ae));
            close($fh);
            return $w;
        },
        sub {
            my $r = $s->stream_get('/f.html', method => 'HEAD', headers => \@ae);
            my $got = "$r->{code} " . ($r->header('Content-Encoding') // 'identity') . ' ' . length($r->{raw});
            return $got eq '200 zstd 0' ? '' : "HEAD: $got";
        },
    );
    my @bad = clients($s, 8, sub { my ($i) = @_; map { $steps[($i + $_) % 4]->($i) } 0 .. 7 });
    is_deeply(\@bad, [], "$m: 8 clients at once, each with a static file, a CGI stream, a self-proxied CGI "
                       . 'stream and a HEAD twice: every status and body is right') or diag(join("\n", @bad));

    # A graceful restart while 8 responses wait half-way.
    my $gates = $s->root . '/gates';
    my ($restart, $waiting) = ('', 0);
    @bad = clients($s, 8, sub { wrong('gate.cgi', $s->get('/gate.cgi?r', headers => \@ae)) }, sub {
        my $deadline = time + 20;
        sleep(0.05) while ($waiting = () = glob("$gates/r.*")) < 8 && time < $deadline;
        $restart = $s->restart('USR1') if $waiting == 8;
        write_file("$gates/r", '');
    });
    is($waiting, 8, "$m: 8 responses in flight at once");
    like($restart, qr/resuming normal operations/, "$m: a graceful restart while they wait");
    is_deeply(\@bad, [], "$m: the 8 responses in flight across the restart: each completes and decodes")
        or diag(join("\n", @bad));
    unlike($s->error_log, qr/exit signal/, "$m: across the restart no child crashed");

    my $pid = $s->pid;
    ok($s->stop, "$m: httpd exits on SIGTERM without SIGKILL");
    is_deeply([group($pid)], [], "$m: no process is left in its process group");
    unlike($s->error_log, qr/exit signal|AH00046/, "$m: at the stop no child crashed or needed SIGKILL");

    # ZstdContextCache 2, with 8 clients at once and 3 CGI streams each. One
    # more response alone after them makes the last trace line of each
    # child count what it holds idle when it exits. A prefork child serves
    # one response at a time, so it never holds more than 1.
    my %frees = free_counter("$dir/frees-$m");
    my $c = server(loglevel => 'info zstd:trace1', conf => $conf . "ZstdContextCache 2\n", env => \%frees);
    @bad = clients($c, 8, sub { map { wrong('CGI stream', $c->get('/stream.cgi', headers => \@ae)) } 1 .. 3 });
    push @bad, grep { $_ ne '' } wrong('CGI stream alone', $c->get('/stream.cgi', headers => \@ae));
    is_deeply(\@bad, [], "$m, ZstdContextCache 2: 8 clients at once with 3 CGI streams each, then one alone: each decodes")
        or diag(join("\n", @bad));
    my @ev = $c->cache_events;
    ok(scalar(grep { $_->[1] eq 'reused' } @ev), "$m, ZstdContextCache 2: contexts are reused");
    my $most = $m eq 'prefork' ? 1 : 2;
    ok(@ev && !grep({ $_->[3] > $most } @ev), "$m, ZstdContextCache 2: no child ever holds more than $most idle");
    my %idle = map { $_->[0] => $_->[3] } @ev;
    my $before = %frees && -e $frees{ZT_FREE_LOG} ? scalar(my @l = split(/\n/, read_file($frees{ZT_FREE_LOG}))) : 0;
    $pid = $c->pid;
    $c->stop;
    my $deadline = time + 20;
    sleep(0.05) while group($pid) && time < $deadline;
    SKIP: {
        skip 'no C compiler for the ZSTD_freeCCtx stand-in', 1 unless %frees;
        my @lines = -e $frees{ZT_FREE_LOG} ? split(/\n/, read_file($frees{ZT_FREE_LOG})) : ();
        is_deeply([sort @lines[$before .. $#lines]], [sort map { ($_) x $idle{$_} } keys %idle],
                  "$m, ZstdContextCache 2: each child frees what it holds idle when it exits, once each")
            or diag(explain(\%idle, [@lines[$before .. $#lines]], [map { "@$_" } @ev]),
                    grep { /AH0004[56]|exit signal/ } split(/\n/, $c->error_log));
    }

    # A signal to a test, as a Ctrl-C of prove sends to every test, stops
    # the server the test started. It reaches only the test, since httpd
    # has a process group of its own.
    for my $sig (@{$signal{$m}}) {
        if (($SIG{$sig} // '') eq 'IGNORE') {
            SKIP: { skip("SIG$sig is ignored here, so the harness leaves it alone", 2) }
            next;
        }
        my $file = "$dir/pid-$m-$sig";
        my $t = fork() // die "fork: $!";
        if (!$t) {
            POSIX::setpgid(0, 0);
            $ENV{ZT_TMP} = $sigtmp;
            my $srv = eval { server() };
            write_file($file, $srv ? $srv->pid : 'none');
            sleep(60);
            $srv->stop if $srv;
            File::Temp::cleanup();
            POSIX::_exit(0);
        }
        my $deadline = time + 30;
        sleep(0.05) until -s $file || time > $deadline;
        my $h = -s $file ? read_file($file) : 'none';
        kill($sig, -$t);
        waitpid($t, 0);
        my $st = $?;
        ok(POSIX::WIFSIGNALED($st) && POSIX::WTERMSIG($st) == $signo{$sig},
           "$m: SIG$sig ends the test by that signal") or diag("status $st, httpd $h");
        $deadline = time + 20;
        sleep(0.05) while $h =~ /^\d+$/ && group($h) && time < $deadline;
        ok($h =~ /^\d+$/ && !group($h), "$m: SIG$sig to the test stops its httpd and every process of it");
        kill('KILL', -$h) if $h =~ /^\d+$/ && group($h);
    }
}

# stop() sends SIGKILL to the whole process group of a prefork httpd whose
# parent is stuck, here stopped with SIGSTOP, once its timeout runs out. For
# one whose parent crashed and was reaped, here killed with SIGKILL, it
# returns at once and kills the children the parent left, as it does when
# the parent dies after stop() sent it SIGTERM.
{
    my $s = server(mpm => 'prefork');
    my $pid = $s->pid;
    my @kids = $s->children;
    kill('STOP', $pid);
    ok(!$s->stop(timeout => 3), 'prefork, parent stopped with SIGSTOP: stop() returns false after its timeout');
    my $deadline = time + 10;
    sleep(0.05) while group($pid) && time < $deadline;
    ok(@kids == 8 && !group($pid), 'prefork, parent stopped with SIGSTOP: no process of its group is left, the 8 children included')
        or diag(scalar(@kids) . ' children, left: ' . join(' ', group($pid)));
    kill('KILL', -$pid) if group($pid);

    $s = server(mpm => 'prefork');
    $pid = $s->pid;
    @kids = $s->children;
    kill('KILL', $pid);
    waitpid($pid, 0);
    my $t0 = time;
    my $ok = $s->stop;
    my $took = time - $t0;
    ok(!$ok && $took < 1, 'prefork, parent killed with SIGKILL: stop() returns false within a second')
        or diag("stop returned " . ($ok // 'undef') . " after $took s");
    $deadline = time + 10;
    sleep(0.05) while group($pid) && time < $deadline;
    ok(@kids == 8 && !group($pid), 'prefork, parent killed with SIGKILL: no process of its group is left, the 8 children included')
        or diag(scalar(@kids) . ' children, left: ' . join(' ', group($pid)));
    kill('KILL', -$pid) if group($pid);

    # The parent is stopped, so the SIGTERM waits, and a helper kills it
    # once the SIGTERM is pending.
    $s = server(mpm => 'prefork');
    $pid = $s->pid;
    @kids = $s->children;
    kill('STOP', $pid);
    $deadline = time + 10;
    sleep(0.01) until (eval { read_file("/proc/$pid/stat") } // '') =~ /^\d+ \(.*\) T / || time > $deadline;
    my $k = fork() // die "fork: $!";
    if (!$k) {
        my $end = time + 10;
        sleep(0.01) until (eval { read_file("/proc/$pid/status") } // '') =~ /^ShdPnd:\s*([0-9a-f]+)/m
                          && hex(substr($1, -8)) & 0x4000 || time > $end;
        kill('KILL', $pid);
        POSIX::_exit(0);
    }
    $t0 = time;
    $ok = $s->stop(timeout => 10);
    $took = time - $t0;
    waitpid($k, 0);
    ok(!$ok && $took < 5, 'prefork, parent killed after the SIGTERM: stop() returns false before its timeout')
        or diag("stop returned " . ($ok // 'undef') . " after $took s");
    $deadline = time + 10;
    sleep(0.05) while group($pid) && time < $deadline;
    ok(@kids == 8 && !group($pid), 'prefork, parent killed after the SIGTERM: no process of its group is left, the 8 children included')
        or diag(scalar(@kids) . ' children, left: ' . join(' ', group($pid)));
    kill('KILL', -$pid) if group($pid);
}

done_testing();
