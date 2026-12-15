package ZstdTest;

# Test helpers for mod_zstd: start httpd with a generated config on a free
# port, send requests with curl and inspect zstd frames.
#
# Environment:
#   ZT_HTTPD     the httpd binary
#   ZT_MODULES   the directory holding httpd's shared modules
#   ZT_MOD_ZSTD  the mod_zstd.so under test
#   ZT_TMP       a scratch directory (default: the system temp directory)
#   ZT_KEEP      keep each server root after the test when set
#   ZT_H2C       when set, every server loads mod_http2 with "Protocols h2c
#                http/1.1" and get() sends its requests over h2c. h2c needs
#                event or worker: mod_http2 does not support prefork.
#   ZT_MPM       the MPM every server loads: event (the default), worker or
#                prefork. start_httpd(mpm => ...) overrides it for one server.

use strict;
use warnings;

use Exporter 'import';
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Spec;
use File::Basename qw(basename dirname);
use IO::Socket::INET;
use POSIX qw(:sys_wait_h);
use Time::HiRes qw(sleep time);

our @EXPORT = qw(start_httpd config_test rename_module zstd_decode
                 zstd_decode_partial zstd_frames gen_text write_file read_file h2c_mpm
                 preload free_counter);

my @servers;

# On SIGINT, SIGTERM, SIGHUP, SIGQUIT or SIGPIPE, as from a Ctrl-C of prove,
# stop every server this process started, then die of the signal. A signal
# that is ignored when the module loads, as nohup ignores SIGHUP, stays
# ignored. $handled holds the signals that get the handler.
my $handled = POSIX::SigSet->new;
for my $sig (qw(INT TERM HUP QUIT PIPE)) {
    next if ($SIG{$sig} // '') eq 'IGNORE';
    $handled->addset(POSIX->can("SIG$sig")->());
    $SIG{$sig} = sub {
        $_->stop for @servers;
        $SIG{$sig} = 'DEFAULT';
        POSIX::sigprocmask(POSIX::SIG_UNBLOCK(), POSIX::SigSet->new(POSIX->can("SIG$sig")->()));
        kill($sig, $$);
    };
}

for my $var (qw(ZT_HTTPD ZT_MODULES ZT_MOD_ZSTD)) {
    die "ZstdTest: $var is not set\n" unless $ENV{$var};
}
die "ZstdTest: $ENV{ZT_HTTPD} is not executable\n" unless -x $ENV{ZT_HTTPD};
die "ZstdTest: $ENV{ZT_MOD_ZSTD} does not exist\n" unless -f $ENV{ZT_MOD_ZSTD};
make_path($ENV{ZT_TMP}) if $ENV{ZT_TMP};

sub write_file {
    my ($path, $data, $mode) = @_;
    make_path(dirname($path));
    open(my $fh, '>:raw', $path) or die "open $path: $!";
    print $fh $data;
    close($fh) or die "close $path: $!";
    chmod($mode, $path) if defined $mode;
}

sub read_file {
    my ($path) = @_;
    open(my $fh, '<:raw', $path) or die "open $path: $!";
    local $/;
    my $data = <$fh>;
    close($fh);
    return defined $data ? $data : '';
}

# The MOD_ZSTD_VERSION of the module under test.
sub module_version {
    my ($v) = read_file($ENV{ZT_MOD_ZSTD}) =~ m{mod_zstd/(\d+\.\d+\.\d+)\0};
    die "ZstdTest: no mod_zstd version in $ENV{ZT_MOD_ZSTD}\n" unless defined $v;
    return $v;
}

# Deterministic text that compresses about as well as prose.
sub gen_text {
    my ($len, $seed) = @_;
    my @words = qw(zstd apache filter bucket brigade window level frame
                   block stream content encoding header request response
                   module server client buffer flush end continue pledge
                   the of and to in is for on with as by at from);
    my $x = defined $seed ? $seed : 1;
    my $out = '';
    my $n = 0;
    while (length($out) < $len) {
        $x = ($x * 1103515245 + 12345) % 2147483648;
        $out .= $words[($x >> 16) % @words];
        $out .= (++$n % 12) ? ' ' : sprintf(" %d.\n", $x % 1000);
    }
    return substr($out, 0, $len);
}

sub _modules_conf {
    my (@mods) = @_;
    my $dir = $ENV{ZT_MODULES};
    my $conf = '';
    for my $m (@mods) {
        my $file = "$dir/mod_$m.so";
        die "ZstdTest: module $file not found\n" unless -f $file;
        $conf .= "LoadModule ${m}_module $file\n";
    }
    return $conf;
}

sub _free_port {
    my $s = IO::Socket::INET->new(Listen => 1, LocalAddr => '127.0.0.1',
                                  LocalPort => 0, Proto => 'tcp', ReuseAddr => 1)
        or die "ZstdTest: cannot bind a port: $!";
    my $port = $s->sockport;
    close($s);
    return $port;
}

sub _conf {
    my ($self, $port) = @_;
    my $root = $self->{root};
    my $pf = $self->{mpm} eq 'prefork';
    my @mods = ("mpm_$self->{mpm}", qw(unixd authz_core mime log_config dir filter
                headers setenvif), $pf ? 'cgi' : 'cgid', qw(alias env), @{$self->{modules}});
    push @mods, 'http2' if $self->{h2c} && !grep { $_ eq 'http2' } @mods;
    my $conf = "ServerRoot \"$root\"\n"
        . "Listen 127.0.0.1:$port\n"
        . "ServerName 127.0.0.1\n"
        . "PidFile $root/logs/httpd.pid\n"
        . "DefaultRuntimeDir $root/logs\n"
        . "ErrorLog $root/logs/error_log\n"
        . "LogLevel $self->{loglevel}\n"
        . _modules_conf(@mods)
        . "LoadModule zstd_module $ENV{ZT_MOD_ZSTD}\n"
        . ($self->{h2c} ? "Protocols h2c http/1.1\n" : '')
        . ($pf ? join('', map { "$_ $self->{children}\n" }
                      qw(StartServers ServerLimit MaxRequestWorkers MinSpareServers MaxSpareServers))
               : "StartServers 1\nServerLimit 1\nThreadLimit 8\nThreadsPerChild 8\n"
               . "MaxRequestWorkers 8\nMinSpareThreads 1\nMaxSpareThreads 8\n")
        . "Timeout 30\n"
        . ($pf ? '' : "ScriptSock $root/logs/cgisock\n")
        . "TypesConfig $root/conf/mime.types\n"
        . "AddType text/html .html\nAddType text/plain .txt\n"
        . "AddType application/octet-stream .bin\n"
        . "DocumentRoot \"$root/htdocs\"\n"
        . "<Directory \"$root/htdocs\">\n"
        . "    Require all granted\n"
        . "    Options +ExecCGI\n"
        . "    AddHandler cgi-script .cgi\n"
        . "</Directory>\n"
        . "LogFormat \"%r|%>s|%{zstd_in}n|%{zstd_out}n|%{zstd_ratio}n\" zstd\n"
        . "CustomLog $root/logs/access_log zstd\n";
    my $extra = $self->{conf};
    $extra =~ s/__ROOT__/$root/g;
    $extra =~ s/__PORT__/$port/g;
    return $conf . $extra;
}

sub _setup {
    my (%opt) = @_;
    my $tmp = $ENV{ZT_TMP} || File::Spec->tmpdir;
    make_path($tmp);
    my $mpm = $opt{mpm} || $ENV{ZT_MPM} || 'event';
    die "ZstdTest: unknown MPM '$mpm'\n" unless $mpm =~ /^(?:event|worker|prefork)$/;
    my $self = bless {
        root     => tempdir('zt-XXXXXXXX', DIR => $tmp, CLEANUP => !$ENV{ZT_KEEP}),
        conf     => defined $opt{conf} ? $opt{conf} : '',
        modules  => $opt{modules} || [],
        loglevel => $opt{loglevel} || 'info',
        env      => $opt{env} || {},
        h2c      => exists $opt{h2c} ? $opt{h2c} : $ENV{ZT_H2C},
        mpm      => $mpm,
        children => $mpm eq 'prefork' && !$opt{one_child} ? 8 : 1,
        owner    => $$,
    }, __PACKAGE__;
    die "ZstdTest: h2c needs event or worker, mod_http2 does not support prefork (AH10034)\n"
        if $self->{h2c} && $mpm eq 'prefork';
    my $root = $self->{root};
    make_path("$root/htdocs", "$root/logs", "$root/conf");
    write_file("$root/conf/mime.types", '');
    my $files = $opt{files} || {};
    for my $f (keys %$files) {
        write_file("$root/htdocs/$f", $files->{$f});
        utime(1735689600, 1735689600, "$root/htdocs/$f");
    }
    my $scripts = $opt{scripts} || {};
    for my $f (keys %$scripts) {
        write_file("$root/htdocs/$f", "#!$^X\n" . $scripts->{$f}, 0755);
    }
    $opt{prepare}->($root) if $opt{prepare};
    return $self;
}

sub _spawn {
    my ($self, $mask, @args) = @_;
    my $root = $self->{root};
    my $pid = $self->{pid} = fork();
    if (!defined $pid) {
        POSIX::sigprocmask(POSIX::SIG_SETMASK(), $mask) if $mask;
        die "fork: $!";
    }
    if ($pid == 0) {
        POSIX::sigprocmask(POSIX::SIG_SETMASK(), $mask) if $mask;
        open(STDIN, '<', '/dev/null');
        open(STDOUT, '>>', "$root/logs/stderr");
        open(STDERR, '>&', \*STDOUT);
        $ENV{$_} = $self->{env}{$_} for keys %{$self->{env}};
        POSIX::setpgid(0, 0) unless $args[0] eq '-t';
        exec($ENV{ZT_HTTPD}, @args) or POSIX::_exit(127);
    }
    return $pid;
}

# The MPM for a server that serves h2c: ZT_MPM's, or event in place of
# prefork.
sub h2c_mpm {
    my $m = $ENV{ZT_MPM} || 'event';
    return $m eq 'prefork' ? 'event' : $m;
}

# Start httpd and wait until it accepts connections. Dies with the logs if
# it does not start, so a test can never pass against a missing server.
# httpd runs in a process group of its own, since prefork's stop signals
# the whole group. Options: conf (more config; __ROOT__ and __PORT__ are
# replaced), files and scripts (path => content under the document root;
# scripts get a Perl #! line and run as CGI), modules (more shared modules
# to load), loglevel, env (environment for httpd), h2c (serve h2c as
# ZT_H2C does; 0 turns it off), mpm (in place of ZT_MPM), one_child (prefork starts 1
# child, not 8; for a server whose test reads one child's /proc and makes
# no concurrent or self-proxied request), prepare (code called with the
# server root before httpd starts).
sub start_httpd {
    my (%opt) = @_;
    my $self = _setup(%opt);
    my $root = $self->{root};
    push @servers, $self;
    for my $try (1 .. 5) {
        my $port = _free_port();
        write_file("$root/conf/httpd.conf", $self->_conf($port));
        unlink("$root/logs/error_log", "$root/logs/stderr");
        my $old = POSIX::SigSet->new;
        POSIX::sigprocmask(POSIX::SIG_BLOCK(), $handled, $old);
        my $pid = $self->{pid} = $self->_spawn($old, '-DFOREGROUND', '-f', "$root/conf/httpd.conf");
        POSIX::sigprocmask(POSIX::SIG_SETMASK(), $old);
        my $deadline = time + 20;
        my $up = 0;
        while (time < $deadline) {
            if (waitpid($pid, WNOHANG) == $pid) {
                $pid = $self->{pid} = 0;
                last;
            }
            my $s = IO::Socket::INET->new(PeerAddr => '127.0.0.1',
                                          PeerPort => $port, Proto => 'tcp');
            if ($s) {
                close($s);
                $up = 1;
                last;
            }
            sleep(0.05);
        }
        my $log;
        while (1) {
            if ($up && waitpid($pid, WNOHANG) == $pid) {
                $pid = $self->{pid} = 0;
            }
            $log = (-e "$root/logs/error_log" ? read_file("$root/logs/error_log") : '')
                 . (-e "$root/logs/stderr" ? read_file("$root/logs/stderr") : '');
            last if !$up || !$pid || $log =~ /mod_zstd cl:/ || time > $deadline;
            sleep(0.05);
        }
        if ($up && $pid && $log =~ /mod_zstd cl:/) {
            $self->{port} = $port;
            return $self;
        }
        if ($pid) {
            kill('TERM', $pid);
            waitpid($pid, 0);
        }
        $self->{pid} = 0;
        next if $log =~ /Address already in use/;
        die "ZstdTest: httpd did not start"
            . ($up ? " (no mod_zstd startup line)" : '') . ":\n$log";
    }
    die "ZstdTest: httpd did not start: no free port";
}

# Run httpd -t on a generated config. Returns (exit status, output). A run
# that takes longer than the timeout option (default 30 seconds) is killed
# and returns 124. httpd -t stays in this process's group, where a Ctrl-C
# reaches it.
sub config_test {
    my (%opt) = @_;
    my $self = _setup(%opt);
    my $root = $self->{root};
    write_file("$root/conf/httpd.conf", $self->_conf(_free_port()));
    my $pid = $self->_spawn(undef, '-t', '-f', "$root/conf/httpd.conf");
    my $deadline = time + ($opt{timeout} || 30);
    my $status;
    while (1) {
        if (waitpid($pid, WNOHANG) == $pid) {
            $status = $? >> 8;
            last;
        }
        if (time > $deadline) {
            kill('KILL', $pid);
            waitpid($pid, 0);
            $status = 124;
            last;
        }
        sleep(0.05);
    }
    return ($status, read_file("$root/logs/stderr")
                     . (-e "$root/logs/error_log" ? read_file("$root/logs/error_log") : ''));
}

# The LoadModule line of a test module whose directive "ZtRename FROM TO"
# renames FROM to TO when httpd reads it, after the directives above it.
# apxs (ZT_APXS, or the one next to ZT_HTTPD) builds it once. Returns undef
# without apxs.
my $rename_so;
sub rename_module {
    my $apxs = $ENV{ZT_APXS} || dirname($ENV{ZT_HTTPD}) . '/apxs';
    return undef unless -x $apxs;
    if (!$rename_so) {
        my $dir = tempdir('mod-XXXXXXXX', DIR => $ENV{ZT_TMP} || File::Spec->tmpdir,
                          CLEANUP => 1);
        write_file("$dir/mod_zt_rename.c", <<'C');
#include "httpd.h"
#include "http_config.h"
#include "apr_file_io.h"

static const char *set_rename(cmd_parms *cmd, void *dummy, const char *from,
                              const char *to)
{
    (void)dummy;
    if (apr_file_rename(from, to, cmd->temp_pool) != APR_SUCCESS) {
        return "ZtRename failed";
    }
    return NULL;
}

static const command_rec rename_cmds[] = {
    AP_INIT_TAKE2("ZtRename", set_rename, NULL, RSRC_CONF, "Rename FROM to TO"),
    {NULL}
};

module AP_MODULE_DECLARE_DATA zt_rename_module = {
    STANDARD20_MODULE_STUFF, NULL, NULL, NULL, NULL, rename_cmds, NULL
};
C
        system("cd '$dir' && '$apxs' -c mod_zt_rename.c > build.log 2>&1") == 0
            or die "apxs failed:\n" . read_file("$dir/build.log");
        $rename_so = "$dir/.libs/mod_zt_rename.so";
    }
    return "LoadModule zt_rename_module $rename_so\n";
}

# Build a shared object for LD_PRELOAD from C source. Returns its path, or
# undef without a C compiler.
sub preload {
    my ($name, $c) = @_;
    return undef unless system('cc --version >/dev/null 2>&1') == 0;
    my $dir = tempdir('so-XXXXXXXX', DIR => $ENV{ZT_TMP} || File::Spec->tmpdir, CLEANUP => 1);
    write_file("$dir/$name.c", $c);
    system("cc -shared -fPIC -o '$dir/$name.so' '$dir/$name.c' -ldl") == 0
        or die "ZstdTest: cannot build $name.so\n";
    return "$dir/$name.so";
}

# The environment for an httpd in which each ZSTD_freeCCtx call of the
# module at ZT_MOD_ZSTD on a context appends the caller's pid to $file, one
# line each. Empty without a C compiler.
sub free_counter {
    my ($file) = @_;
    my $so = preload('frees', <<'C') or return ();
#define _GNU_SOURCE
#include <dlfcn.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
size_t ZSTD_freeCCtx(void *cctx) {
    size_t (*real)(void *) = (size_t (*)(void *)) dlsym(RTLD_NEXT, "ZSTD_freeCCtx");
    const char *mod = getenv("ZT_FREE_MODULE"), *name;
    Dl_info info;
    if (cctx && mod && dladdr(__builtin_return_address(0), &info) && info.dli_fname
        && (name = strrchr(info.dli_fname, '/')) && strcmp(name + 1, mod) == 0) {
        char line[64];
        int fd = open(getenv("ZT_FREE_LOG"), O_WRONLY | O_APPEND | O_CREAT, 0644);
        int n = snprintf(line, sizeof(line), "%d\n", (int) getpid());
        if (fd >= 0) {
            if (write(fd, line, n) != n) {
            }
            close(fd);
        }
    }
    return real(cctx);
}
C
    return (LD_PRELOAD => $so, ZT_FREE_LOG => $file, ZT_FREE_MODULE => basename($ENV{ZT_MOD_ZSTD}));
}

sub port { $_[0]{port} }
sub root { $_[0]{root} }
sub pid  { $_[0]{pid} }
sub mpm  { $_[0]{mpm} }
sub url  { "http://127.0.0.1:$_[0]{port}$_[1]" }
sub h2c  { $_[0]{h2c} }

# The protocol of get() requests as %r logs it.
sub protocol { $_[0]{h2c} ? 'HTTP/2.0' : 'HTTP/1.1' }

sub error_log { read_file("$_[0]{root}/logs/error_log") }

# What ZstdContextCache logged with zstd:trace1 after offset $from of the
# error log: [pid, what, size, idle] for each line, where what is reused,
# kept or freed and idle counts the contexts idle in that child after it.
sub cache_events {
    my ($self, $from) = @_;
    my @e;
    for my $line (split(/\n/, substr($self->error_log, $from // 0))) {
        push @e, [$1, $2, $3, $4] if $line =~ /\[pid (\d+)\b.*ZstdContextCache: (reused|kept|freed) a context of (\d+) bytes, (\d+) idle/;
    }
    return @e;
}

# The error log once it matches $re, or as it is after 20 seconds.
sub error_log_until {
    my ($self, $re) = @_;
    my $deadline = time + 20;
    my $log;
    while (1) {
        $log = $self->error_log;
        last if $log =~ $re || time > $deadline;
        sleep(0.05);
    }
    return $log;
}

# Restart the server with signal USR1 (graceful) or HUP, after writing its
# config again from the conf option when there is one. Returns what the
# error log gained, once httpd logs that it resumed or after the timeout
# option (default 60 seconds).
sub restart {
    my ($self, $signal, %opt) = @_;
    if (defined $opt{conf}) {
        $self->{conf} = $opt{conf};
        write_file("$self->{root}/conf/httpd.conf", $self->_conf($self->{port}));
    }
    my $before = length($self->error_log);
    kill($signal, $self->{pid});
    my $deadline = time + ($opt{timeout} || 60);
    my $log;
    while (1) {
        $log = substr($self->error_log, $before);
        last if $log =~ /resuming normal operations/ || time > $deadline;
        sleep(0.05);
    }
    return $log;
}

# The access log lines, waiting until at least $n are there.
sub access_log {
    my ($self, $n) = @_;
    my $path = "$self->{root}/logs/access_log";
    my $deadline = time + 10;
    my @lines;
    while (1) {
        @lines = -e $path ? split(/\n/, read_file($path)) : ();
        last if !defined $n || @lines >= $n || time > $deadline;
        sleep(0.05);
    }
    return @lines;
}

# The pids of the MPM child processes, waiting up to 10 s until all of
# them run. Under prefork that is every child of httpd. Otherwise it is
# those with more than one thread, which leaves out the cgid daemon.
sub children {
    my ($self) = @_;
    my $deadline = time + 10;
    my @kids;
    while (1) {
        @kids = ();
        for my $stat (glob('/proc/[0-9]*/stat')) {
            open(my $fh, '<', $stat) or next;
            my $line = <$fh>;
            close($fh);
            next unless defined $line && $line =~ /^(\d+) \(.*\) \S (\d+) /;
            next unless $2 == $self->{pid};
            my $pid = $1;
            my @tasks = glob("/proc/$pid/task/*");
            push @kids, $pid if $self->{mpm} eq 'prefork' || @tasks > 1;
        }
        last if @kids >= $self->{children} || time > $deadline;
        sleep(0.05);
    }
    return @kids;
}

# Stop httpd with SIGTERM. True when it exits with status 0 within the
# timeout option (default 15 seconds). Otherwise its process group gets
# SIGKILL, so no MPM child outlives it, and stop returns false. An httpd
# that has already exited, or that this process cannot reap, gets no
# SIGTERM.
sub stop {
    my ($self, %opt) = @_;
    return 1 unless $self->{pid} && $self->{owner} == $$;
    my $pid = $self->{pid};
    if (waitpid($pid, WNOHANG) != 0) {
        $self->{pid} = 0;
        kill('KILL', -$pid);
        return 0;
    }
    kill('TERM', $pid);
    my $deadline = time + ($opt{timeout} || 15);
    my ($gone, $ok) = (0, 0);
    while (time < $deadline) {
        if (waitpid($pid, WNOHANG) == $pid) {
            ($gone, $ok) = (1, $? == 0);
            last;
        }
        sleep(0.05);
    }
    kill('KILL', -$pid) unless $ok;
    waitpid($pid, 0) unless $gone;
    $self->{pid} = 0;
    return $ok;
}

END {
    my $rc = $?;
    $_->stop for @servers;
    $? = $rc;
}

# Send a request with curl. Options: headers (array), method ('GET' or
# 'HEAD'), timeout (seconds). Returns a hash with code, headers (lower-case
# names, each an array of values), header (first value by name), body,
# curl (curl's exit status) and err (curl's message).
sub get {
    my ($self, $path, %opt) = @_;
    my $dir = tempdir('req-XXXXXXXX', DIR => $self->{root}, CLEANUP => 0);
    my @cmd = ('curl', '-sS', $self->{h2c} ? '--http2-prior-knowledge' : '--http1.1',
               '-D', "$dir/h", '-o', "$dir/b",
               '-w', '%{http_code}', '--max-time', $opt{timeout} || 60);
    push @cmd, '-I' if ($opt{method} || 'GET') eq 'HEAD';
    push @cmd, '-H', $_ for @{$opt{headers} || []};
    push @cmd, $self->url($path);
    my $pid = open(my $fh, '-|') // die "fork: $!";
    if ($pid == 0) {
        open(STDERR, '>', "$dir/e");
        exec(@cmd) or POSIX::_exit(127);
    }
    local $/;
    my $code = <$fh>;
    close($fh);
    my %r = (curl => $? >> 8, code => $code + 0,
             body => ($opt{method} || 'GET') eq 'HEAD' || !-e "$dir/b" ? '' : read_file("$dir/b"),
             err => read_file("$dir/e"), headers => {});
    my $raw = -e "$dir/h" ? read_file("$dir/h") : '';
    my @blocks = split(/\r\n\r\n/, $raw);
    my $last = @blocks ? $blocks[-1] : '';
    for my $line (split(/\r\n/, $last)) {
        next unless $line =~ /^([^:\s]+):\s*(.*)$/;
        push @{$r{headers}{lc $1}}, $2;
    }
    $r{raw_headers} = $last;
    return bless \%r, 'ZstdTest::Response';
}

# Decode a zstd stream with the zstd CLI, with zstd's -D DICT when a
# dictionary file is given. Returns the decoded bytes, or undef with $@ set
# to zstd's message.
sub zstd_decode {
    my ($data, $dict) = @_;
    my $dir = tempdir('dec-XXXXXXXX', DIR => $ENV{ZT_TMP} || File::Spec->tmpdir,
                      CLEANUP => 1);
    write_file("$dir/in.zst", $data);
    my $d = defined $dict ? "-D '$dict'" : '';
    my $rc = system("zstd -d -q -c --no-progress $d -- '$dir/in.zst' > '$dir/out' 2> '$dir/err'");
    if ($rc != 0) {
        $@ = read_file("$dir/err");
        return undef;
    }
    return read_file("$dir/out");
}

# Decode what zstd can of a stream that may be cut short.
sub zstd_decode_partial {
    my ($data) = @_;
    my $dir = tempdir('dec-XXXXXXXX', DIR => $ENV{ZT_TMP} || File::Spec->tmpdir,
                      CLEANUP => 1);
    write_file("$dir/in.zst", $data);
    system("zstd -d -q -c --no-progress -- '$dir/in.zst' > '$dir/out' 2> /dev/null");
    return read_file("$dir/out");
}

# Parse zstd frames. Returns a list of hashes: window (Window_Size or
# undef for a single-segment frame), content_size (undef when absent),
# checksum, and blocks, each with type ('raw', 'rle' or 'compressed') and
# size (bytes on the wire after its header). Dies on a malformed stream.
sub zstd_frames {
    my ($data) = @_;
    my @frames;
    my $pos = 0;
    my $len = length($data);
    while ($pos < $len) {
        die "short frame at $pos\n" if $len - $pos < 6;
        my $magic = unpack('V', substr($data, $pos, 4));
        if (($magic & 0xFFFFFFF0) == 0x184D2A50) {
            my $size = unpack('V', substr($data, $pos + 4, 4));
            $pos += 8 + $size;
            next;
        }
        die sprintf("bad magic 0x%08x at %d\n", $magic, $pos) if $magic != 0xFD2FB528;
        $pos += 4;
        my $fhd = ord(substr($data, $pos++, 1));
        my $fcs_flag = $fhd >> 6;
        my $single = ($fhd >> 5) & 1;
        my $checksum = ($fhd >> 2) & 1;
        my $did_flag = $fhd & 3;
        my %f = (checksum => $checksum, single_segment => $single, blocks => []);
        if (!$single) {
            my $wd = ord(substr($data, $pos++, 1));
            my $log = 10 + ($wd >> 3);
            my $base = 2 ** $log;
            $f{window} = $base + ($base / 8) * ($wd & 7);
        }
        $pos += (0, 1, 2, 4)[$did_flag];
        my $fcs_size = (($single ? 1 : 0), 2, 4, 8)[$fcs_flag];
        if ($fcs_size) {
            my $fcs = 0;
            for my $i (reverse 0 .. $fcs_size - 1) {
                $fcs = $fcs * 256 + ord(substr($data, $pos + $i, 1));
            }
            $fcs += 256 if $fcs_size == 2;
            $f{content_size} = $fcs;
            $pos += $fcs_size;
        }
        $f{window} = $f{content_size} if $single;
        while (1) {
            die "short block header at $pos\n" if $len - $pos < 3;
            my $h = unpack('V', substr($data, $pos, 3) . "\0");
            $pos += 3;
            my $last = $h & 1;
            my $type = ('raw', 'rle', 'compressed', 'reserved')[($h >> 1) & 3];
            my $size = $h >> 3;
            die "reserved block type at $pos\n" if $type eq 'reserved';
            my $wire = $type eq 'rle' ? 1 : $size;
            push @{$f{blocks}}, { type => $type, size => $wire, decoded => $type eq 'compressed' ? undef : $size };
            $pos += $wire;
            last if $last;
        }
        $pos += 4 if $checksum;
        die "truncated frame\n" if $pos > $len;
        push @frames, \%f;
    }
    return @frames;
}

1;

package ZstdTest::Response;

# All values of a header, joined with ", ", or undef when absent.
sub header {
    my ($r, $name) = @_;
    my $v = $r->{headers}{lc $name};
    return $v ? join(', ', @$v) : undef;
}

1;

package ZstdTest;

# Send one HTTP/1.1 request on a raw socket and record when each piece of
# the response arrives. Options: headers (array), method (default GET),
# timeout (seconds), abort (close the connection with a reset once this
# many body bytes arrived). Returns a hash: code, headers (lower-case
# names), t_headers (seconds from the request to the end of the header
# block), raw (every byte after the header block, still chunked), arrivals
# ([seconds, raw length] pairs), body (dechunked) and complete (the
# response ended as its framing says).
sub stream_get {
    my ($self, $path, %opt) = @_;
    my $sock = IO::Socket::INET->new(PeerAddr => '127.0.0.1', PeerPort => $self->{port},
                                     Proto => 'tcp') or die "connect: $!";
    binmode($sock);
    my $req = ($opt{method} || 'GET') . " $path HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n";
    $req .= "$_\r\n" for @{$opt{headers} || []};
    $req .= "\r\n";
    my $t0 = time;
    print $sock $req;
    my ($buf, $head, $t_headers, @arrivals) = ('');
    my $deadline = $t0 + ($opt{timeout} || 60);
    while (time < $deadline) {
        my $rin = '';
        vec($rin, fileno($sock), 1) = 1;
        my $n = select(my $rout = $rin, undef, undef, 0.05);
        next unless $n;
        my $got = sysread($sock, my $chunk, 65536);
        last unless $got;
        $buf .= $chunk;
        if (!defined $head && $buf =~ /\r\n\r\n/) {
            ($head, $buf) = split(/\r\n\r\n/, $buf, 2);
            $t_headers = time - $t0;
        }
        push @arrivals, [time - $t0, length $buf] if defined $head;
        if (defined $head && $opt{abort} && length($buf) >= $opt{abort}) {
            setsockopt($sock, Socket::SOL_SOCKET(), Socket::SO_LINGER(), pack('ii', 1, 0));
            last;
        }
    }
    close($sock);
    my %r = (raw => $buf, arrivals => \@arrivals, t_headers => $t_headers, headers => {});
    $head //= '';
    my @lines = split(/\r\n/, $head);
    my $status = shift(@lines) // '';
    $r{code} = $status =~ m{^HTTP/\S+ (\d+)} ? $1 + 0 : 0;
    for my $line (@lines) {
        push @{$r{headers}{lc $1}}, $2 if $line =~ /^([^:\s]+):\s*(.*)$/;
    }
    my $chunked = grep { /chunked/i } @{$r{headers}{'transfer-encoding'} || []};
    ($r{body}, $r{complete}) = $chunked ? _dechunk($buf) : ($buf, 1);
    return bless \%r, 'ZstdTest::Response';
}

# Returns (body, complete) for a chunked body.
sub _dechunk {
    my ($raw) = @_;
    my $body = '';
    while ($raw =~ s/^([0-9a-fA-F]+)[^\r\n]*\r\n//) {
        my $len = hex($1);
        return ($body, 0) if $len == 0 && $raw !~ /^\r\n/ && $raw !~ /\r\n\r\n$/;
        return ($body, 1) if $len == 0;
        if (length($raw) < $len + 2) {
            $body .= substr($raw, 0, $len);
            return ($body, 0);
        }
        $body .= substr($raw, 0, $len);
        $raw = substr($raw, $len + 2);
    }
    return ($body, 0);
}

package ZstdTest::Response;

# The dechunked body as it stood $t seconds after the request.
sub body_at {
    my ($r, $t) = @_;
    my $len = 0;
    for my $a (@{$r->{arrivals}}) {
        last if $a->[0] > $t;
        $len = $a->[1];
    }
    my ($body) = ZstdTest::_dechunk(substr($r->{raw}, 0, $len));
    return $body;
}

1;
