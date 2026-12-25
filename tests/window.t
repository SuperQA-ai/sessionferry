#!/usr/bin/env perl
# Uses the window the way the page does, on imitated computers. Core Perl, git and openssl only.
use strict; use warnings;
use Cwd qw(abs_path); use File::Basename qw(dirname); use File::Find (); use File::Path qw(make_path); use File::Temp qw(tempdir);
use IO::Socket::INET; use JSON::PP; use POSIX (); use Test::More;

my $tool = abs_path(dirname(__FILE__) . '/../plugins/sessionferry/scripts/sessionferry.pl');
my $tmp  = tempdir(CLEANUP => 1);
my $PASS = "made-up p\x{e4}ssphrase";
my @open; my $n = 0;
END { my $rc = $?; local $SIG{PIPE} = 'IGNORE'; ask($_, 'cancel'), ask($_, 'quit') for grep { $_->{port} } @open; $? = $rc }
sub check { my ($name, $code) = @_; subtest($name, $code) if !@ARGV || grep { $name =~ /$_/ } @ARGV }
sub put { my ($p, $d) = @_; make_path(dirname($p)); open my $f, '>:raw', $p or die "$p: $!"; print $f $d; close $f }
sub get { my $p = shift; open my $f, '<:raw', $p or return undef; local $/; <$f> }
sub git_repo { my $d = "$tmp/repo" . ++$n . '.git'; system('git', 'init', '-q', '--bare', $d) == 0 or die; $d }

# Code is read from disk, so these computers use their real folders.
my $here = $^O eq 'darwin' ? 'macos' : $^O =~ /^(?:cygwin|msys)$/ ? 'windows' : 'linux';
sub computer {
    my ($os, $repo) = @_;
    my $pc = { os => $os, dir => "$tmp/pc" . ++$n, s => $os eq 'windows' ? '\\' : '/' };
    make_path("$pc->{dir}/Desktop", "$pc->{dir}/bin");
    $pc->{home} = $pc->{dir};
    if ($os eq 'windows') { chomp($pc->{home} = `cygpath -w '$pc->{dir}'`) }
    $pc->{app} = join $pc->{s}, $pc->{home}, 'code', 'app';
    if ($repo) { my ($rc, $o) = run($pc, 'sync-setup', '--repo', $repo); is($rc, 0, "setup on $os") or diag $o }
    push @open, $pc;
    return $pc;
}
sub run {
    my ($pc, @a) = @_;
    local %ENV = (%ENV, SESSIONFERRY_OS => $pc->{os}, SESSIONFERRY_HOME => $pc->{dir}, SESSIONFERRY_NATIVE_HOME => $pc->{home}, PATH => "$pc->{dir}/bin:$ENV{PATH}");
    delete @ENV{qw(CLAUDE_CONFIG_DIR XDG_CONFIG_HOME XDG_DATA_HOME SESSIONFERRY_PASSPHRASE)};
    my $pid = open(my $p, '-|') // die;
    if (!$pid) { open STDERR, '>&', \*STDOUT; open STDIN, '<', '/dev/null'; exec $^X, $tool, @a }
    local $/; my $o = <$p>; close $p;
    return ($? >> 8, $o // '');
}
sub window {    # open it and wait until it has looked around
    my ($pc, @a) = @_;
    unlink "$pc->{dir}/out";
    my $pid = fork // die;
    if (!$pid) { open STDOUT, '>', "$pc->{dir}/out"; open STDERR, '>&', \*STDOUT; open STDIN, '<', '/dev/null';
        @ENV{qw(SESSIONFERRY_OS SESSIONFERRY_HOME SESSIONFERRY_NATIVE_HOME PATH)} = ($pc->{os}, $pc->{dir}, $pc->{home}, "$pc->{dir}/bin:$ENV{PATH}"); delete $ENV{SESSIONFERRY_PASSPHRASE};
        exec $^X, $tool, 'window', '--no-open', @a or POSIX::_exit(1) }
    $pc->{pid} = $pid;
    for (1 .. 100) { my $o = get("$pc->{dir}/out") // ''; if ($o =~ m{127\.0\.0\.1:(\d+)/#(\w+)}) { @$pc{qw(port token)} = ($1, $2); last } select undef, undef, undef, 0.2 }
    ok($pc->{port}, 'window opens') or diag get("$pc->{dir}/out");
    return settle($pc);
}
sub http {
    my ($pc, $req, $body) = @_;
    my $s = IO::Socket::INET->new(PeerAddr => '127.0.0.1', PeerPort => $pc->{port}, Timeout => 5) or return '';
    $body //= '';
    print $s "$req\r\nContent-Length: " . length($body) . "\r\n\r\n$body";
    local $/; my $r = <$s>; return $r // '';
}
sub ask { my ($pc, $path, $q) = @_; my $r = http($pc, "POST /api/$path HTTP/1.1\r\nHost: 127.0.0.1:$pc->{port}\r\nX-Token: $pc->{token}", encode_json($q || {})); return $r =~ /\AHTTP\/1\.1 200 .*?\r\n\r\n(.*)/s ? decode_json($1) : undef }
sub settle { my ($pc, $until) = @_; my $s; for (1 .. 300) { $s = ask($pc, 'state') or last; last if $s->{job} && ($until ? $until->($s->{job}) : !$s->{job}{running}); select undef, undef, undef, 0.3 } return $s }
sub press { my ($pc, $do, $pass) = @_; ask($pc, 'start', { do => $do, defined $pass ? (pass => $pass) : () }); return settle($pc) }
sub everything { my $d = shift; my $all = ''; File::Find::find({ no_chdir => 1, wanted => sub { $all .= get($_) // '' if -f } }, $d); return $all }
sub chat { my $pc = shift; (my $e = $pc->{app}) =~ s/[^A-Za-z0-9]/-/g; return "$pc->{dir}/.claude/projects/$e/22222222-2222-2222-2222-222222222222.jsonl" }
sub start { my $pc = shift; put(chat($pc), encode_json({ type => 'user', uuid => '11111111-1111-1111-1111-111111111111', cwd => $pc->{app}, sessionId => '22222222-2222-2222-2222-222222222222', message => { content => 'hello' } }) . "\n"); put("$pc->{dir}/code/app/a.txt", "one\n") }

check 'send and get' => sub {
    my $repo = git_repo();
    my $a = computer($here, $repo); start($a);
    my $s = window($a); is($s->{info}{state}, 'pass', 'asks for a passphrase'); ok($s->{info}{first}, 'a new one');
    $s = press($a, 'send', 'short'); is($s->{job}{code}, 1, 'too short is refused'); like($s->{job}{error}, qr/12 characters/, 'and says why');
    $s = press($a, 'send', $PASS); is($s->{job}{code}, 0, 'sends') or diag explain $s; is(scalar @{ $s->{job}{lines} }, 2, 'says what was sent'); is($s->{info}{state}, 'ready', 'and never asks again');

    my $b = computer($here eq 'windows' ? 'macos' : $here, $repo);
    $s = window($b, '--ignore-running'); is($s->{info}{state}, 'pass', 'second computer asks too'); ok(!$s->{info}{first}, 'for the same one');
    $s = press($b, 'get', 'another passphrase'); is($s->{job}{code}, 1, 'wrong one is refused'); like($s->{job}{error}, qr/Wrong passphrase/, 'and says why'); ok(!-e chat($b), 'nothing arrives');
    $s = press($b, 'get', $PASS); is($s->{job}{code}, 0, 'gets') or diag explain $s; ok(-e chat($b), 'the chat'); is(get("$b->{dir}/code/app/a.txt"), "one\n", 'and the code');
    is(scalar @{ $s->{info}{others} }, 1, 'knows the other computer'); ok(!$s->{info}{others}[0]{fresh}, 'and has its latest');
    put("$a->{dir}/code/app/a.txt", "one two\n"); press($a, 'send'); $s = press($b, 'check'); ok($s->{info}{others}[0]{fresh}, 'notices news');
    $s = press($b, 'get'); is(get("$b->{dir}/code/app/a.txt"), "one two\n", 'gets it without a passphrase');
    my $bytes = $PASS; utf8::encode($bytes); is(index(everything($_->{dir}), $bytes), -1, 'the passphrase is stored nowhere') for $a, $b;
};

check 'only the opened page can use it' => sub {
    my $a = computer($here, git_repo()); window($a);
    my ($h, $t) = ("Host: 127.0.0.1:$a->{port}", "X-Token: $a->{token}");
    my $page = http($a, "GET / HTTP/1.1\r\n$h"); like($page, qr/200 OK.*SessionFerry/s, 'the page'); is(index($page, $a->{token}), -1, 'does not contain the token'); like($page, qr/default-src 'none'/, 'and may load nothing else');
    unlike($page, qr/NONCE|innerHTML/, 'page is complete');
    like(http($a, "POST /api/state HTTP/1.1\r\n$h", '{}'), qr/ 403 /, 'no token'); like(http($a, "POST /api/state HTTP/1.1\r\n$h\r\nX-Token: " . 'a' x 32, '{}'), qr/ 403 /, 'wrong token');
    like(http($a, "POST /api/state HTTP/1.1\r\nHost: evil.example:$a->{port}\r\n$t", '{}'), qr/ 403 /, 'another host name'); like(http($a, "POST /api/state HTTP/1.1\r\n$h\r\n$t\r\nOrigin: https://evil.example", '{}'), qr/ 403 /, 'another website');
    like(http($a, "GET /sync.key HTTP/1.1\r\n$h\r\n$t"), qr/ 404 /, 'no files'); like(http($a, "GET /api/state HTTP/1.1\r\n$h\r\n$t"), qr/ 404 /, 'no reading by link');
    ok(ask($a, 'start', { do => 'sync-setup' })->{unknown}, 'only its own four jobs');
    my $idle = IO::Socket::INET->new(PeerAddr => '127.0.0.1', PeerPort => $a->{port}); ok(ask($a, 'state'), 'a silent connection blocks nobody');
    my ($rc, $o) = run($a, 'window', '--no-open'); like($o, qr/:$a->{port}\/#$a->{token}/, 'opening it again shows the same window');
    ask($a, 'quit'); is(waitpid($a->{pid}, 0), $a->{pid}, 'closes'); ok(!-e "$a->{dir}/sessionferry-files/window.json", 'and cleans up');
};

check 'replacing an older window' => sub {    # one that takes a moment to close and then removes its own window.json
    my $a = computer($here, git_repo()); my $file = "$a->{dir}/sessionferry-files/window.json";
    my $srv = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0, Listen => 5) or die "$!";
    put($file, encode_json({ port => $srv->sockport, token => 'a' x 32 }));
    my $pid = fork // die;
    if (!$pid) {
        while (my $s = $srv->accept) {
            my $q = ''; while ($q !~ /\r\n\r\n\{\}/) { sysread $s, my $x, 4096 or last; $q .= $x }
            my $b = $q =~ m{/api/quit} ? '{"ok":1}' : '{"version":"0.0.1"}';
            syswrite $s, "HTTP/1.1 200 OK\r\nContent-Length: " . length($b) . "\r\n\r\n$b"; close $s;
            if ($q =~ m{/api/quit}) { select undef, undef, undef, 1.5; unlink $file; last }
        }
        POSIX::_exit(0);
    }
    close $srv; window($a); waitpid $pid, 0;
    my $w = decode_json(get($file) // '{}'); is($w->{port}, $a->{port}, 'the new window can still be found');
};

check 'after a restart' => sub {    # the computer went off with the window open, so its window.json is still there
    my $a = computer($here, git_repo());
    my $l = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0, Listen => 1); my $gone = $l->sockport; close $l;
    put("$a->{dir}/sessionferry-files/window.json", encode_json({ port => $gone, token => 'a' x 32 }));
    window($a); isnt($a->{token}, 'a' x 32, 'a new one'); ok(ask($a, 'state')->{version}, 'and it answers');
};

check 'waiting for Claude' => sub {
    my $repo = git_repo(); my $a = computer($here, $repo); start($a); window($a); press($a, 'send', $PASS);
    my $b = computer('linux', $repo); put("$b->{dir}/bin/pgrep", "#!/bin/sh\n[ -e '$b->{dir}/open' ]\n"); chmod 0755, "$b->{dir}/bin/pgrep"; put("$b->{dir}/open", '');
    window($b); ask($b, 'start', { do => 'get', pass => $PASS });
    my $s = settle($b, sub { $_[0]{waiting} }); ok($s->{job}{waiting}, 'waits while Claude is open'); ok(ask($b, 'start', { do => 'send' })->{busy}, 'one thing at a time');
    ask($b, 'cancel'); $s = settle($b); ok($s->{job}{cancelled}, 'can be cancelled'); ok(!-e chat($b), 'nothing changed');
    press($b, 'check'); ask($b, 'start', { do => 'get' }); settle($b, sub { $_[0]{waiting} }); unlink "$b->{dir}/open"; $s = settle($b); is($s->{job}{code}, 0, 'goes on by itself once Claude is closed') or diag explain $s;
};

check 'folders' => sub {
    my $repo = git_repo(); my $a = computer($here, $repo); start($a); my $other = $here eq 'windows' ? 'macos' : $here;
    my $native = sub { my $p = shift; if ($here eq 'windows') { chomp($p = `cygpath -w '$p'`) } return $p };
    my $n0 = 3; my $talk = sub { my ($pc, $cwd) = @_; (my $e = $cwd) =~ s/[^A-Za-z0-9]/-/g; my $u = '3333333' . ++$n0 . '-1111-1111-1111-111111111111'; my $f = "$pc->{dir}/.claude/projects/$e/$u.jsonl"; put($f, encode_json({ type => 'user', uuid => $u, cwd => $cwd, sessionId => $u, message => { content => 'x' } }) . "\n"); return $f };
    my ($far, $new) = ("$tmp/far/four", "$a->{dir}/never opened/five"); put("$far/f.txt", "four\n"); put("$new/f.txt", "five\n"); $talk->($a, $native->($far)); $talk->($a, $a->{home});
    my $s = window($a); $s = press($a, 'unlock', $PASS); is($s->{info}{state}, 'ready', 'the passphrase opens the list') or diag explain $s;
    is_deeply([map { $_->{path} } @{ $s->{info}{mine} }], [sort $a->{app}, $native->($far)], 'finds the folders'); ok($s->{info}{bare}, 'says that the home folder itself is not sent');
    my $do = sub { my ($pc, %q) = @_; my $r = ask($pc, 'folders', \%q); my $s = settle($pc); return ($r->{error} // '', $s->{info}) };
    like(($do->($a, op => 'add', path => $a->{home}))[0], qr/whole home folder/, 'not the home folder'); like(($do->($a, op => 'add', path => $native->("$a->{dir}/.claude/projects")))[0], qr/own folders/, "not Claude's"); like(($do->($a, op => 'add', path => $native->("$a->{dir}/nowhere")))[0], qr/doesn't exist/, 'not a missing one');
    ok(($do->($a, op => 'add', path => $_))[0], 'nor ' . ($_ // 'nothing')) for '/', 'C:\\', 'relative', "$a->{home}$a->{s}..$a->{s}x", undef, [];
    my ($e, $i) = $do->($a, op => 'add', path => $native->($new)); is($e, '', 'adds one Claude never opened'); is(scalar @{ $i->{mine} }, 3, 'and lists it'); ok(!$i->{bare}, 'and is quiet about home');
    my $l = ask($a, 'look', {}); ok((grep { $_->{name} eq 'never opened' } @{ $l->{dirs} }), 'browses folders'); ok(!(grep { $_->{name} eq '.claude' } @{ $l->{dirs} }), 'not hidden ones'); $l = ask($a, 'look', { path => $l->{up} }); ok(@{ $l->{dirs} } > 0, 'and up'); ok(ask($a, 'look', { path => 'x' })->{error}, 'nothing odd');
    press($a, 'send');

    my $b = computer($other, $repo); window($b); $s = press($b, 'unlock', $PASS); my %t = map { $_->{path} => $_ } @{ $s->{info}{theirs} };
    is(scalar(keys %t), 3, 'the second computer sees them') or diag explain $s; ok(!$t{ $native->($far) }{to}, 'one has no place'); is($t{ $a->{app} }{to}, $b->{app}, 'the others do');
    ($e, $i) = $do->($b, op => 'place', other => $native->($far), path => "$b->{dir}/work/four"); is($e, '', 'gets one'); ($e, $i) = $do->($b, op => 'place', other => $a->{app}, path => "$b->{dir}/elsewhere/app"); is(scalar(grep { !$_->{to} } @{ $i->{theirs} }), 0, 'all have a place');
    like(($do->($b, op => 'place', other => $a->{app}, path => $b->{home}))[0], qr/home folder/, 'not the home folder');
    ask($b, 'quit'); waitpid $b->{pid}, 0; delete $b->{port}; window($b, '--ignore-running'); $s = press($b, 'get'); is($s->{job}{code}, 0, 'gets them') or diag explain $s;
    is(get("$b->{dir}/work/four/f.txt"), "four\n", 'outside home'); is(get("$b->{dir}/elsewhere/app/a.txt"), "one\n", 'in the chosen place'); is(get("$b->{dir}/never opened/five/f.txt"), "five\n", 'the added one'); ok(!-e "$b->{dir}/code/app", 'no second copy'); is(scalar @{ $s->{info}{theirs} }, 0, 'nothing left to choose');
    is(scalar @{ $s->{info}{mine} }, 3, 'and keeps syncing all three');

    put("$b->{dir}/work/four/f.txt", "four, edited\n"); put("$b->{dir}/never opened/five/f.txt", "five, edited\n"); put("$b->{dir}/elsewhere/app/a.txt", "one, edited\n"); press($b, 'send');
    ask($a, 'quit'); waitpid $a->{pid}, 0; delete $a->{port}; window($a, '--ignore-running'); $s = press($a, 'get');
    is(get("$far/f.txt"), "four, edited\n", 'edits come back to the original place'); is(get("$new/f.txt"), "five, edited\n", 'here too'); is(get("$a->{dir}/code/app/a.txt"), "one, edited\n", 'and here'); ok(!-e "$a->{dir}/work" && !-e "$a->{dir}/elsewhere", 'nowhere else');

    # Leaving a folder out must not look like deleting it, on either side.
    ($e, $i) = $do->($a, op => 'switch', path => $a->{app}, on => 0); is($e, '', 'leaves one out'); ok((grep { $_->{path} eq $a->{app} && !$_->{on} } @{ $i->{mine} }), 'shown so');
    put("$a->{dir}/code/app/a.txt", "private\n"); press($a, 'send'); press($b, 'get'); is(get("$b->{dir}/elsewhere/app/a.txt"), "one, edited\n", 'its changes are not sent, and nothing is deleted');
    put("$b->{dir}/elsewhere/app/b.txt", "from b\n"); press($b, 'send'); $s = press($a, 'get'); ok(!-e "$a->{dir}/code/app/b.txt", 'nor brought in'); is(scalar(grep { /SKIPPED/ } @{ $s->{job}{lines} }), 0, 'without complaints');
    ($e, $i) = $do->($a, op => 'add', path => $native->("$a->{dir}/code")); is_deeply([map { $_->{on} } grep { index($_->{path}, $native->("$a->{dir}/code")) == 0 } @{ $i->{mine} }], [1, 0], 'and stays in the list'); press($a, 'send'); $s = press($b, 'get'); is(get("$b->{dir}/elsewhere/app/a.txt"), "one, edited\n", 'even inside a folder that syncs');
    $do->($a, op => 'switch', path => $a->{app}, on => 1); $s = press($a, 'get'); is(get("$a->{dir}/code/app/b.txt"), "from b\n", 'ticked again, it catches up'); is(get("$a->{dir}/code/app/a.txt"), "private\n", 'and the latest edit wins');
};

check 'not set up yet' => sub {
    my $a = computer('linux'); put("$a->{dir}/bin/gh", "#!/bin/sh\nexit 1\n"); chmod 0755, "$a->{dir}/bin/gh";
    my $s = window($a); is($s->{info}{state}, 'setup', 'offers to set it up'); $s = press($a, 'setup'); is($s->{job}{code}, 1, 'not signed in to GitHub'); like($s->{job}{error}, qr/gh auth login/, 'says what to do');
};

check 'icons' => sub {
    for my $os (qw(windows macos linux)) {
        next if $os eq 'windows' && $here ne 'windows';
        my $pc = computer($os); my ($rc, $o) = run($pc, 'app', '--no-open'); is($rc, 0, "$os: made") or diag $o;
        ok(-s "$pc->{dir}/sessionferry-files/sessionferry.pl", "$os: runs its own copy");
        if ($os eq 'macos') {
            my $c = "$pc->{dir}/Desktop/SessionFerry.app/Contents"; ok(-x "$c/MacOS/SessionFerry", 'app can run'); is(system('bash', '-n', "$c/MacOS/SessionFerry"), 0, 'its script is sound'); is(substr(get("$c/Resources/icon.icns"), 0, 4), 'icns', 'icon');
            if ($here eq 'macos') { is(system('plutil', '-lint', '-s', "$c/Info.plist"), 0, 'macOS accepts it') }
        }
        if ($os eq 'linux') { like(get("$pc->{dir}/Desktop/sessionferry.desktop"), qr/^Exec=perl ".*sessionferry\.pl" window$/m, 'starts the window') }
    }
};

# On a test machine only: make the real icon, open it like a double-click, and see that the window answers.
if ($ENV{SESSIONFERRY_REAL_ICON}) { check 'the real icon' => sub {
    delete @ENV{qw(SESSIONFERRY_OS SESSIONFERRY_HOME)};
    my $home = $here eq 'windows' ? $ENV{USERPROFILE} =~ s{\\}{/}gr : $ENV{HOME}; my $o = `'$^X' '$tool' app 2>&1`; is($? >> 8, 0, 'opens') or diag $o; note $o;
    my $w; for (1 .. 90) { $w = eval { decode_json(get("$home/sessionferry-files/window.json")) } and last; sleep 1 } ok($w, 'the window started') or return;
    push @open, $w; my $s = settle($w); is($s->{info}{state}, 'setup', 'and answers') or diag explain $s; is($s->{os}, $here, "on $here");
} }

done_testing();
