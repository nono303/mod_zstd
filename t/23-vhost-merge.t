# Server settings in virtual hosts: a host that has any mod_zstd line keeps
# every server setting it does not set itself.

use strict;
use warnings;

use Test::More;
use Time::HiRes qw(sleep time);
use ZstdTest;

my $text = gen_text(20_000);
my @hosts = qw(plain dir level etag note own);

my $s = start_httpd(
    files => { map { ("$_.html" => $text) } @hosts },
    loglevel => 'info zstd:debug',
    conf => <<'CONF',
SetOutputFilter ZSTD_COMPRESS
ZstdCompressionLevel 3
ZstdAlterETag Remove
ZstdFilterNote Input zstd_in
ZstdFilterNote Output zstd_out
ZstdFilterNote Ratio zstd_ratio
LogFormat "%{Host}i|%{zstd_in}n|%{zstd_out}n|%{zstd_ratio}n|%{own_in}n|%{own_out}n|%{own_ratio}n" notes
CustomLog __ROOT__/logs/notes_log notes
<VirtualHost 127.0.0.1:__PORT__>
    ServerName plain.test
</VirtualHost>
<VirtualHost 127.0.0.1:__PORT__>
    ServerName dir.test
    <Directory "__ROOT__/htdocs/none">
        ZstdMinLength 1
    </Directory>
</VirtualHost>
<VirtualHost 127.0.0.1:__PORT__>
    ServerName level.test
    ZstdCompressionLevel 5
</VirtualHost>
<VirtualHost 127.0.0.1:__PORT__>
    ServerName etag.test
    ZstdAlterETag NoChange
</VirtualHost>
<VirtualHost 127.0.0.1:__PORT__>
    ServerName note.test
    ZstdFilterNote Ratio own_ratio
</VirtualHost>
<VirtualHost 127.0.0.1:__PORT__>
    ServerName own.test
    ZstdCompressionLevel 15
    ZstdAlterETag AddSuffix
    ZstdFilterNote Input own_in
    ZstdFilterNote Output own_out
    ZstdFilterNote Ratio own_ratio
</VirtualHost>
CONF
);

# What each host did: the level from the debug line, the ETag, and the
# notes as the access log shows them.
my %got;
for my $h (@hosts) {
    my $r = $s->get("/$h.html", headers => ["Host: $h.test", 'Accept-Encoding: zstd']);
    my $etag = $r->header('ETag');
    $got{$h} = {
        body => $r->{body},
        coding => $r->header('Content-Encoding') // 'none',
        etag => !defined $etag ? 'none' : $etag =~ /-zstd"$/ ? 'suffix' : 'unchanged',
        out => length($r->{body}),
    };
}
my $deadline = time + 10;
my $log;
while (1) {
    $log = $s->error_log;
    last if $log =~ m{GET /own\.html } || time > $deadline;
    sleep(0.05);
}
for my $h (@hosts) {
    $got{$h}{level} = $log =~ m{GET /\Q$h\E\.html \S+ \[c:(-?\d+) } ? $1 : 'no debug line';
}
my $path = $s->root . '/logs/notes_log';
$deadline = time + 10;
my @lines;
while (1) {
    @lines = -e $path ? split(/\n/, read_file($path)) : ();
    last if @lines >= @hosts || time > $deadline;
    sleep(0.05);
}
for my $line (@lines) {
    my ($host, @notes) = split(/\|/, $line, -1);
    next unless $host =~ /^(\w+)\.test$/ && $got{$1};
    @{$got{$1}}{qw(zstd_in zstd_out zstd_ratio own_in own_out own_ratio)} = @notes;
}

sub notes {
    my ($h, @names) = @_;
    return join(' ', map { "$_=" . ($got{$h}{$_} // 'no log line') } @names);
}
# The notes as they should be: name => 1 for a note with its value, name =>
# 0 for one that must be unset, in the order given.
sub want {
    my ($h, @set) = @_;
    my ($in, $out) = (length($text), $got{$h}{out});
    my %v = (in => $in, out => $out, ratio => int($out * 100 / $in));
    my @w;
    while (my ($name, $on) = splice(@set, 0, 2)) {
        my ($k) = $name =~ /_(\w+)$/;
        push @w, "$name=" . ($on ? $v{$k} : '-');
    }
    return join(' ', @w);
}

is(zstd_decode($got{dir}{body}) // '', $text, 'the dir.test response is zstd and decodes');

# A host without mod_zstd lines shares the main server's settings; httpd
# does that on its own.
is(join(' ', @{$got{plain}}{qw(level etag)}, notes('plain', qw(zstd_in zstd_out zstd_ratio))),
   join(' ', 3, 'none', want('plain', zstd_in => 1, zstd_out => 1, zstd_ratio => 1)),
   'premise: a host without mod_zstd lines has the main server\'s settings');

# ZstdMinLength in a <Directory> the request does not even reach.
is($got{dir}{level}, 3, 'ZstdMinLength in a Directory: the level is the main server\'s');
is($got{dir}{etag}, 'none', 'ZstdMinLength in a Directory: ZstdAlterETag is the main server\'s');
is(notes('dir', 'zstd_in'), want('dir', zstd_in => 1),
   'ZstdMinLength in a Directory: the Input note is the main server\'s');
is(notes('dir', 'zstd_out'), want('dir', zstd_out => 1),
   'ZstdMinLength in a Directory: the Output note is the main server\'s');
is(notes('dir', 'zstd_ratio'), want('dir', zstd_ratio => 1),
   'ZstdMinLength in a Directory: the Ratio note is the main server\'s');

is($got{level}{level}, 5, 'ZstdCompressionLevel 5 in a host: its own level');
is($got{level}{etag}, 'none', 'a host with its own level: ZstdAlterETag is the main server\'s');
is(notes('level', qw(zstd_in zstd_out zstd_ratio)),
   want('level', zstd_in => 1, zstd_out => 1, zstd_ratio => 1),
   'a host with its own level: the notes are the main server\'s');

is($got{etag}{etag}, 'unchanged', 'ZstdAlterETag NoChange in a host: its own ETag mode');
is($got{etag}{level}, 3, 'a host with its own ETag mode: the level is the main server\'s');
is(notes('etag', qw(zstd_in zstd_out zstd_ratio)),
   want('etag', zstd_in => 1, zstd_out => 1, zstd_ratio => 1),
   'a host with its own ETag mode: the notes are the main server\'s');

is(notes('note', qw(own_ratio zstd_ratio)), want('note', own_ratio => 1, zstd_ratio => 0),
   'ZstdFilterNote Ratio in a host: its own Ratio note, not the main server\'s');
is(notes('note', qw(zstd_in zstd_out)), want('note', zstd_in => 1, zstd_out => 1),
   'a host with its own Ratio note: the Input and Output notes are the main server\'s');
is($got{note}{level}, 3, 'a host with its own Ratio note: the level is the main server\'s');
is($got{note}{etag}, 'none', 'a host with its own Ratio note: ZstdAlterETag is the main server\'s');

# A host that sets a value equal to the default keeps it.
is($got{own}{level}, 15, 'ZstdCompressionLevel 15, the default, in a host: level 15');
is($got{own}{etag}, 'suffix', 'ZstdAlterETag AddSuffix, the default, in a host: the -zstd suffix');
is(notes('own', qw(own_in zstd_in)), want('own', own_in => 1, zstd_in => 0),
   'ZstdFilterNote Input in a host: its own Input note, not the main server\'s');
is(notes('own', qw(own_out zstd_out)), want('own', own_out => 1, zstd_out => 0),
   'ZstdFilterNote Output in a host: its own Output note, not the main server\'s');
is(notes('own', qw(own_ratio zstd_ratio)), want('own', own_ratio => 1, zstd_ratio => 0),
   'ZstdFilterNote Ratio in a host: its own Ratio note, not the main server\'s');

$s->stop;
done_testing();
