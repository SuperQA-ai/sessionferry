#!/usr/bin/env perl
# Syncs made-up sessions between imitated computers through a shared folder. Core Perl and openssl only.
use strict; use warnings;
use Cwd qw(abs_path); use Digest::SHA qw(sha256_hex); use File::Basename qw(dirname); use File::Find (); use File::Path qw(make_path remove_tree); use File::Temp qw(tempdir);
use JSON::PP; use Test::More;

my $tool = abs_path(dirname(__FILE__) . '/../plugins/sessionferry/scripts/sessionferry.pl');
my $tmp  = tempdir(CLEANUP => 1);
my ($ACC, $ORG, $OTHER) = map { my $c = $_; join '-', map { $c x $_ } 8, 4, 4, 4, 12 } qw(a b c);
my ($S1, $S2, $S3) = map { my $c = $_; join '-', map { $c x $_ } 8, 4, 4, 4, 12 } qw(1 2 3);
my %APP = (macos => 'Library/Application Support/Claude', linux => '.config/Claude', windows => 'AppData/Roaming/Claude');
my %HOME = (windows => 'C:\\Users\\ann', macos => '/Users/ann.b', linux => '/home/ann');
my ($n, $clock) = (0, 1790000000);
sub check { my ($name, $code) = @_; subtest($name, $code) if !@ARGV || grep { $name =~ /$_/ } @ARGV }

sub enc { my $s = shift; $s =~ s/[^A-Za-z0-9]/-/g; $s }
sub put { my ($p, $d, $how) = @_; make_path(dirname($p)); open my $f, ($how // '>') . ':raw', $p or die "$p: $!"; print $f $d; close $f; utime ++$clock, $clock, $p }
sub get { my $p = shift; open my $f, '<:raw', $p or return undef; local $/; <$f> }
sub js  { JSON::PP->new->utf8->canonical->encode(shift) }
sub uuid { my $h = sha256_hex('msg' . ++$n); join '-', unpack 'A8 A4 A4 A4 A12', $h }
sub git_repo { my $d = "$tmp/repo" . ++$n . '.git'; system('git', 'init', '-q', '--bare', $d) == 0 or die; $d }
sub shared { my $d = "$tmp/drive" . ++$n; make_path($d); $d }
sub computer {
    my ($os, $drive, @setup) = @_;
    my $d = "$tmp/pc" . ++$n;
    make_path("$d/$APP{$os}/claude-code-sessions/$ACC/$ORG");
    my $pc = { os => $os, home => $HOME{$os}, dir => $d, pr => "$d/.claude/projects", store => "$d/$APP{$os}/claude-code-sessions/$ACC/$ORG", s => $os eq 'windows' ? '\\' : '/' };
    $pc->{app} = join $pc->{s}, $pc->{home}, 'code', 'my.app';
    if ($drive) { my ($rc, $o) = run($pc, 'sync-setup', $drive =~ /\.git$/ ? '--repo' : '--folder', $drive, @setup); is($rc, 0, "setup on $os") or diag $o }
    return $pc;
}
sub run {
    my ($pc, @a) = @_;
    local %ENV = (SESSIONFERRY_PASSPHRASE => 'correct horse battery', %ENV, SESSIONFERRY_OS => $pc->{os}, SESSIONFERRY_HOME => $pc->{dir}, SESSIONFERRY_NATIVE_HOME => $pc->{home});
    delete @ENV{qw(CLAUDE_CONFIG_DIR XDG_CONFIG_HOME)};
    my $pid = open(my $p, '-|') // die;
    if (!$pid) { open STDERR, '>&', \*STDOUT; open STDIN, '<', '/dev/null'; exec $^X, $tool, @a }
    local $/; my $o = <$p>; close $p;
    return ($? >> 8, $o // '');
}
sub sync { my ($pc, @a) = @_; my ($rc, $o) = run($pc, 'sync', '--ignore-running', @a); is($rc, 0, "sync on $pc->{os}") or diag $o; unlike($o, qr/uninitialized| at \S+ line \d/, 'no Perl warnings'); return $o }
sub talk_file { my ($pc, $id) = @_; return "$pc->{pr}/" . enc($pc->{app}) . "/$id.jsonl" }
sub say_in {    # one message, with the app's own notes around it
    my ($pc, $id, $text) = @_;
    put(talk_file($pc, $id), js({ type => 'mode', mode => 'default', sessionId => $id }) . "\n"
        . js({ type => 'user', uuid => uuid(), cwd => $pc->{app}, sessionId => $id, message => { content => $text } }) . "\n", '>>');
    my $f = "$pc->{store}/local_$id.json";
    if (-e $f) { my $d = decode_json(get($f)); $d->{lastActivityAt} = ++$clock; put($f, js($d)) }
}
sub start {
    my ($pc, $id, $title) = @_;
    put("$pc->{store}/local_$id.json", js({ sessionId => "local_$id", cliSessionId => $id, cwd => $pc->{app}, originCwd => $pc->{app}, title => $title, isArchived => JSON::PP::false,
        lastActivityAt => 1, permissionMode => 'bypassPermissions', bridgeSessionIds => ['x'], promptAppendSnapshot => { a => 1 } }));
    say_in($pc, $id, "$title begins");
}
sub said { my $f = shift; return join '|', map { $_->{message} ? $_->{message}{content} : () } map { decode_json($_) } split /\n/, get($f) // '' }
sub talks { my $pc = shift; my @r = sort map { said($_) } glob("$pc->{pr}/*/*.jsonl"); return @r }
sub record { my ($pc, $id) = @_; my $d = get("$pc->{store}/local_$id.json"); return $d ? decode_json($d) : undef }
sub titles { my $pc = shift; my @r; for (glob("'$pc->{store}'/local_*.json")) { push @r, decode_json(get($_))->{title} } return join '|', sort @r }

for my $pair ([qw(windows macos)], [qw(macos windows)], [qw(windows linux)], [qw(linux macos)], [qw(macos macos)], [qw(windows macos repo)]) { my ($x, $y, $git) = @$pair; check $git ? 'repo: back and forth' : "back and forth, $x and $y" => sub {
    my $drive = $git ? git_repo() : shared();
    my ($a, $b) = map { computer($_, $drive) } $x, $y;
    start($a, $S1, 'Plan'); put("$a->{pr}/" . enc($a->{app}) . "/$S1/subagents/agent-1.jsonl", js({ type => 'user', uuid => uuid(), cwd => $a->{app}, sessionId => $S1, message => { content => 'sub' } }) . "\n");
    sync($a); my $o = sync($b);
    like($o, qr/1 new conversation/, 'arrives'); is(said(talk_file($b, $S1)), 'Plan begins', 'with its text');
    my ($l) = grep { $_->{cwd} } map { decode_json($_) } split /\n/, get(talk_file($b, $S1)); is($l->{cwd}, $b->{app}, 'folder converted');
    is(decode_json(get("$b->{pr}/" . enc($b->{app}) . "/$S1/subagents/agent-1.jsonl"))->{cwd}, $b->{app}, 'subagent too');
    my $r = record($b, $S1); is_deeply([@$r{qw(title cwd originCwd permissionMode)}], ['Plan', $b->{app}, $b->{app}, 'default'], 'in the app list');
    ok(!exists $r->{bridgeSessionIds} && !exists $r->{promptAppendSnapshot}, "without the other computer's links");
    is(decode_json(get("$b->{dir}/.claude/settings.json"))->{cleanupPeriodDays}, 3650, 'history protected');

    # Opening it on the first computer writes notes; that must not count as continuing it.
    put(talk_file($a, $S1), js({ type => 'last-prompt', sessionId => $S1 }) . "\n", '>>');
    say_in($b, $S1, 'more on b'); sync($b); $o = sync($a);
    like($o, qr/1 continued/, 'comes back'); is(said(talk_file($a, $S1)), 'Plan begins|more on b', 'continued, not copied');
    is((map { decode_json($_)->{cwd} // () } split /\n/, get(talk_file($a, $S1)))[-1], $a->{app}, 'in this folder');
    is(record($a, $S1)->{lastActivityAt}, record($b, $S1)->{lastActivityAt}, 'app list knows it is newer'); is(record($a, $S1)->{permissionMode}, 'bypassPermissions', "this computer's own setting kept");
    for ($b, $a, $b, $a) { $o = sync($_); like($o, qr/Received:  nothing new/, 'quiet when nothing changed') } like($o, qr/Sent:      nothing new/, 'sends nothing');
    is(scalar(talks($_)), 1, 'one conversation') for $a, $b;
} }

for my $git (0, 1) { check $git ? 'repo: continued on both' : 'continued on both' => sub {
    my $drive = $git ? git_repo() : shared();
    my ($a, $b) = map { computer($_, $drive) } qw(windows macos);
    start($a, $S1, 'Plan'); sync($a); sync($b);
    say_in($a, $S1, 'a1'); say_in($b, $S1, 'b1'); sync($a);
    my $o = sync($b); like($o, qr/continued on both computers/, 'says so');
    is(said(talk_file($b, $S1)), 'Plan begins|b1', 'the one here is untouched');
    sync($_) for $a, $b, $a, $b;
    is_deeply([talks($_)], ['Plan begins|a1', 'Plan begins|b1'], "$_->{os} has both, once each") for $a, $b;
    is(() = titles($_) =~ /Plan/g, 2, 'both in the app list') for $a, $b;
    my ($copy) = grep { said($_) eq 'Plan begins|a1' } glob("$b->{pr}/*/*.jsonl"); my ($cid) = $copy =~ m{([^/]+)\.jsonl$};
    is((grep { ($_->{sessionId} // '') ne $cid } map { decode_json($_) } split /\n/, get($copy)), 0, 'the copy has its own id');
    say_in($a, $S1, 'a2'); sync($a); sync($b); is(said($copy), 'Plan begins|a1|a2', 'the copy keeps following');
    say_in($b, $cid, 'a3 from b'); sync($b); sync($a); is(said(talk_file($a, $S1)), 'Plan begins|a1|a2|a3 from b', 'and can be continued back');
    sync($_) for $a, $b; is(scalar(talks($_)), 2, 'still two') for $a, $b;
} }

check 'titles, archiving, deleting' => sub {
    my $drive = shared();
    my ($a, $b) = map { computer($_, $drive) } qw(macos linux);
    start($a, $S1, 'One'); start($a, $S2, 'Two'); sync($a); sync($b);
    my $f = "$b->{store}/local_$S1.json"; my $d = decode_json(get($f)); $d->{title} = 'Renamed'; $d->{isArchived} = JSON::PP::true; put($f, js($d));
    sleep 1; sync($b); sync($a);
    is(record($a, $S1)->{title}, 'Renamed', 'new title arrives'); ok(record($a, $S1)->{isArchived}, 'archived'); like(get("$a->{store}/local_$S1.json"), qr/"isArchived":true/, 'as true');
    $d = decode_json(get("$a->{store}/local_$S1.json")); $d->{isArchived} = JSON::PP::false; put("$a->{store}/local_$S1.json", js($d)); sleep 1; sync($a); sync($b);
    ok(!record($b, $S1)->{isArchived}, 'and unarchived again');
    unlink talk_file($b, $S2), "$b->{store}/local_$S2.json"; sync($b); sync($b);
    ok(!-e talk_file($b, $S2) && !record($b, $S2), 'deleted stays deleted'); sync($a); ok(-e talk_file($a, $S2), 'and is not deleted elsewhere');
};

check 'memory notes' => sub {
    my $drive = shared();
    my ($a, $b) = map { computer($_, $drive) } qw(windows macos);
    my ($ma, $mb) = map { "$_->{pr}/" . enc($_->{app}) . '/memory/MEMORY.md' } $a, $b;
    start($a, $S1, 'One'); put($ma, "v1\n"); sync($a); sync($b); is(get($mb), "v1\n", 'arrives');
    put($mb, "v2\n"); sync($b); put($mb, "v3\n"); sync($b); sync($a); is(get($ma), "v3\n", 'newer version taken, even after two edits');
    put($ma, "from a\n"); put($mb, "from b\n"); sync($a); my $o = sync($b);
    like($o, qr/changed on both computers/, 'says so'); is(get($mb), "from b\n", 'yours stays');
    my $kept = ''; File::Find::find({ no_chdir => 1, wanted => sub { $kept .= get($_) if -f } }, "$b->{dir}/sessionferry-files/sync-kept"); like($kept, qr/from a/, 'the other one is saved');
    $o = sync($b); unlike($o, qr/changed on both/, 'said once');
};

check 'memory notes, latest edit' => sub {
    my $kept = sub { my $pc = shift; my $x = ''; File::Find::find({ no_chdir => 1, wanted => sub { $x .= get($_) if -f } }, "$pc->{dir}/sessionferry-files/sync-kept") if -d "$pc->{dir}/sessionferry-files/sync-kept"; return $x };
    my $two = sub { my $drive = shared(); my ($a, $b) = map { computer($_, $drive) } qw(windows macos); start($a, $S1, 'One'); return ($a, $b, map { "$_->{pr}/" . enc($_->{app}) . '/memory/MEMORY.md' } $a, $b) };

    my ($a, $b, $ma, $mb) = $two->();    # an old copy that came some other way, and never synced
    put($mb, "one\n"); put($ma, "one\ntwo\n"); sync($a); my $o = sync($b);
    is(get($mb), "one\ntwo\n", 'the later one replaces an old copy'); like($o, qr/changed on both computers.*yours is saved/s, 'says so'); is($kept->($b), "one\n", 'the old copy is saved');
    $o = sync($a); is(get($ma), "one\ntwo\n", 'and it stays on the first computer'); unlike($o, qr/changed on both/, 'without asking again');
    put($mb, "three\n"); sync($b); sync($a); is(get($ma), "three\n", 'later edits travel as usual');

    put($mb, "from b\n"); put($ma, "from a, later\n"); sync($a); sync($b); sync($a);
    is(get($_), "from a, later\n", 'changed on both: the later one everywhere') for $ma, $mb; like($kept->($b), qr/from b/, 'the other one is saved');

    ($a, $b, $ma, $mb) = $two->();    # the older one is sent first
    put($ma, "old\n"); put($mb, "new\n"); sync($a); sync($b); sync($a); is(get($_), "new\n", 'sent second: still the later one') for $ma, $mb;

    ($a, $b, $ma, $mb) = $two->();
    put($ma, "x\n"); put($mb, "y\n"); utime 1790000000, 1790000000, $ma, $mb; sync($a); sync($b); sync($a); is(get($ma), get($mb), 'the same second: both agree');
};

check 'folders outside home' => sub {
    my $drive = shared();
    my $a = computer('windows', $drive); my $b = computer('macos', $drive);
    put("$a->{pr}/D--work/$S1.jsonl", js({ type => 'user', uuid => uuid(), cwd => 'D:\\work', sessionId => $S1, message => { content => 'x' } }) . "\n");
    sync($a); my $o = sync($b); like($o, qr{! D:\\work \(from .*\) has no place on this computer yet, so it was SKIPPED. Set one with --map}, 'asks for a folder');
    my ($rc) = run($b, 'sync-setup', '--map', 'D:\\work=/opt/jobs'); is($rc, 0, 'map added');
    sync($b); ok(-e "$b->{pr}/-opt-jobs/$S1.jsonl", 'arrives once mapped');
    put("$b->{pr}/-opt-jobs/$S1.jsonl", js({ type => 'user', uuid => uuid(), cwd => '/opt/jobs', sessionId => $S1, message => { content => 'y' } }) . "\n", '>>');
    sync($b); $o = sync($a); unlike($o, qr/SKIPPED/, 'the way back needs no second map'); is(said("$a->{pr}/D--work/$S1.jsonl"), 'x|y', 'and lands in the same place');
};

check 'the shared folder gives nothing away' => sub {
    my $drive = shared();
    my $a = computer('windows', $drive); start($a, $S1, 'Zebra secret'); put("$a->{pr}/" . enc($a->{app}) . '/memory/MEMORY.md', "zebra\n"); sync($a);
    my ($all, @f) = (''); File::Find::find({ no_chdir => 1, wanted => sub { push @f, $_ if -f; $all .= "$_\n" . (-f $_ ? get($_) : '') } }, "$drive/sessionferry-sync");
    unlike($all, qr/zebra|my.app|ann|\Q$S1/i, 'no text, names, folders or ids'); unlike($all, qr/correct horse/, 'no passphrase');
    my $home = ''; File::Find::find({ no_chdir => 1, wanted => sub { $home .= get($_) if -f } }, "$a->{dir}/sessionferry-files"); unlike($home, qr/correct horse/, 'nor on this computer');
    ok(!-e "$a->{dir}/sessionferry-files/sync-tmp", 'temporary files removed');

    my $b = computer('macos', $drive);
    { local $ENV{SESSIONFERRY_PASSPHRASE} = 'wrong wrong wrong'; my ($rc, $o) = run($b, 'sync', '--ignore-running'); is($rc, 1, 'wrong passphrase refused'); like($o, qr/Wrong passphrase/, 'says so') }
    ok(!-e $b->{pr}, 'nothing written');
    my ($blob) = grep { m{/b/} } @f; my $good = get($blob); my $bad = $good; substr($bad, 40, 1) ^= "\1"; my %keep = map { $_ => get($_) } grep { m{/b/} } @f;
    for (keys %keep) { my $x = $keep{$_}; substr($x, 20, 1) ^= "\1"; put($_, $x) }
    my $o = sync($b); like($o, qr/still arriving/, 'changed files refused'); is(scalar(talks($b)), 0, 'and not used');
    put($_, $keep{$_}) for keys %keep; sync($b); is(scalar(talks($b)), 1, 'fine once they are whole');
    my ($ix) = grep { m{/index$} } @f; put($ix, substr(get($ix), 0, 100)); $o = sync($b); like($o, qr/damaged or still arriving/, 'half-arrived list is waited for'); is(scalar(talks($b)), 1, 'nothing lost');
};

check 'sending while Claude is open' => sub {
    my $drive = shared();
    my ($a, $b) = map { computer($_, $drive) } qw(macos windows);
    start($a, $S1, 'One'); put(talk_file($a, $S1), '{"type":"user","uuid":"half', '>>');
    my ($rc, $o) = run($a, 'sync', '--send-only'); is($rc, 0, 'works') or diag $o;
    $o = sync($b); is(said(talk_file($b, $S1)), 'One begins', 'half-written line left out');
    say_in($b, $S1, 'two'); sync($b); ($rc, $o) = run($a, 'sync', '--send-only'); like($o, qr/Waiting:   1 changed conversation/, 'says what is waiting');
    unlike(get(talk_file($a, $S1)), qr/two/, 'and changes nothing here');
};

check 'only chosen projects, other account, no terminal' => sub {
    my $drive = shared();
    my $a = computer('macos', $drive, '--project', '/Users/ann.b/code'); start($a, $S1, 'One');
    put("$a->{pr}/-private/$S2.jsonl", js({ type => 'user', uuid => uuid(), cwd => '/private', sessionId => $S2, message => { content => 'private' } }) . "\n"); sync($a);
    my $b = computer('macos', $drive); my $o = sync($b); is(scalar(talks($b)), 1, 'only the chosen project'); unlike($o, qr/private/, 'the other is not even named');
    my $c = computer('linux', $drive); remove_tree("$c->{dir}/$APP{linux}/claude-code-sessions"); make_path("$c->{dir}/$APP{linux}/claude-code-sessions/$OTHER/$ORG");
    (my $rc, $o) = run($c, 'sync', '--ignore-running'); is($rc, 1, 'other account stops'); like($o, qr/different Claude account/, 'says so'); ok(!-e $c->{pr}, 'nothing written');
    my $d = computer('linux', shared()); { local $ENV{SESSIONFERRY_PASSPHRASE}; delete $ENV{SESSIONFERRY_PASSPHRASE}; local $HOME{x};
        local %ENV = (%ENV, SESSIONFERRY_OS => 'linux', SESSIONFERRY_HOME => $d->{dir}, SESSIONFERRY_NATIVE_HOME => $d->{home}); $o = `"$^X" "$tool" sync --send-only 2>&1 </dev/null`; }
    like($o, qr/needs your passphrase once/, 'never asks for the passphrase outside a terminal');
};

check 'very long lines' => sub {
    my $drive = shared();
    my ($a, $b) = map { computer($_, $drive) } qw(windows macos);
    start($a, $S1, 'Big'); say_in($a, $S1, 'x\\"y ' x 1_500_000); my $t0 = time;
    sync($a); sync($b); say_in($b, $S1, 'after'); sync($b); sync($a);
    like(substr(said(talk_file($a, $S1)), -7), qr/\|after$/, 'goes both ways'); cmp_ok(time - $t0, '<', 60, 'without getting slow');
};

for my $git (0, 1) { check $git ? 'repo: three computers, random use' : 'three computers, random use' => sub {
    my $seed = $ENV{SYNC_SEED} // time; srand $seed; note "SYNC_SEED=$seed";
    my $drive = $git ? git_repo() : shared();
    my @pc = map { computer($_, $drive) } qw(windows macos linux);
    my @all; my $k = 0;
    start($pc[0], $S1, 'R1'); start($pc[1], $S2, 'R2');
    for my $step (1 .. 30) {
        my $pc = $pc[rand @pc];
        if (rand() < 0.5) { my @f = glob("$pc->{pr}/*/*.jsonl") or next; my ($id) = $f[rand @f] =~ m{([^/]+)\.jsonl$}; my $w = 'm' . ++$k; say_in($pc, $id, $w); push @all, said(talk_file($pc, $id)) }
        else { my ($rc, $o) = run($pc, 'sync', '--ignore-running'); $rc == 0 && $o !~ /line \d|  !/ or fail("step $step") || diag $o }
    }
    for (1 .. 3) { run($_, 'sync', '--ignore-running') for @pc }
    my @t = map { [talks($_)] } @pc;
    is_deeply($t[1], $t[0], 'second computer has the same conversations as the first'); is_deeply($t[2], $t[0], 'and so does the third');
    my $lost = 0; for my $x (@all) { $lost++ unless grep { index("$_|", "$x|") == 0 } @{ $t[0] } } is($lost, 0, 'every message is still there, in order');
    my %dup; $dup{$_}++ for @{ $t[0] }; is((grep { $_ > 1 } values %dup), 0, 'no duplicates');
    is(() = titles($_) =~ /R\d/g, scalar @{ $t[0] }, 'every conversation is in the app list once') for @pc;
    my ($rc, $o) = run($pc[0], 'sync', '--ignore-running'); like($o, qr/Received:  nothing new\nReceived code:  nothing new\n(?:Uploading.*\n)?Sent:      nothing new\nSent code: nothing new/, 'then quiet');
    diag "SYNC_SEED=$seed" unless Test::More->builder->is_passing;
} }

# Code is really read from disk, so these imitated computers use their real folders.
my $here = $^O eq 'darwin' ? 'macos' : $^O =~ /^(?:cygwin|msys)$/ ? 'windows' : 'linux';
sub real_computer {
    my ($os, $drive, @setup) = @_;
    my $pc = computer($os);
    $pc->{home} = $pc->{dir};
    if ($os eq 'windows') { chomp($pc->{home} = `cygpath -w '$pc->{dir}'`) }
    $pc->{app} = join $pc->{s}, $pc->{home}, 'code', 'my.app';
    $pc->{code} = "$pc->{dir}/code/my.app";
    my ($rc, $o) = run($pc, 'sync-setup', $drive =~ /\.git$/ ? '--repo' : '--folder', $drive, @setup); is($rc, 0, "setup on $os") or diag $o;
    return $pc;
}
sub git { my ($d, $cmd) = @_; my $o = `git -C '$d' -c user.name=t -c user.email=t\@t $cmd 2>&1`; $o =~ s/\s+\z//; return $o }
sub old { my ($p, $ago) = @_; utime time - $ago, time - $ago, $p }

for my $git (0, 1) { check $git ? 'repo: code' : 'code' => sub {
    my $drive = $git ? git_repo() : shared();
    my $a = real_computer($here, $drive); my $b = real_computer($here eq 'windows' ? 'macos' : $here, $drive);
    start($a, $S1, 'One'); my ($x, $y) = map { $_->{code} } $a, $b;
    put("$x/run.sh", "#!/bin/sh\necho hi\n"); chmod 0755, "$x/run.sh"; put("$x/.env", "KEY=zebra\n"); put("$x/node_modules/m/i.js", 'x'); put("$x/loose/notes.txt", "n1\n"); put("$x/big.bin", join '', map { chr(int rand 256) } 1 .. 3000);
    put("$a->{dir}/.claude/CLAUDE.md", "be brief\n"); put("$a->{dir}/.claude/.credentials.json", 'secret'); put("$a->{dir}/.claude/skills/s1/SKILL.md", "skill\n");
    git($x, 'init -q -b main'); put("$x/.gitignore", "node_modules/\n"); git($x, 'add run.sh .gitignore'); git($x, 'commit -qm first'); put("$x/draft.txt", "not committed\n");
    my $o = sync($a); like($o, qr/Sent code: .*changed file/, 'code sent'); $o = sync($b);
    is(get("$y/draft.txt"), "not committed\n", 'uncommitted work arrives'); is(get("$y/.env"), "KEY=zebra\n", '.env too'); ok(-x "$y/run.sh", 'script still runs'); is(get("$y/big.bin"), get("$x/big.bin"), 'binary file intact');
    is(git($y, 'log --format=%s'), 'first', 'git history'); is(git($y, 'status --porcelain'), git($x, 'status --porcelain'), 'same git status'); ok(!-e "$y/node_modules", 'node_modules left out');
    is(get("$b->{dir}/.claude/CLAUDE.md"), "be brief\n", "Claude's instructions"); ok(-e "$b->{dir}/.claude/skills/s1/SKILL.md", 'skills'); ok(!-e "$b->{dir}/.claude/.credentials.json", 'never the sign-in');
    sync($_) for $a, $b;    # the checks above made git rewrite its index
    for ($a, $b) { $o = sync($_); like($o, qr/Received code:  nothing new/, 'quiet'); like($o, qr/Sent code: nothing new/, 'nothing resent') }

    put("$y/draft.txt", "edited on b\n"); utime time, time, "$y/draft.txt"; unlink "$y/loose/notes.txt"; git($y, 'checkout -q -b feature'); put("$y/new.txt", "new\n"); git($y, 'add new.txt'); git($y, 'commit -qm second');
    sync($b); $o = sync($a);
    is(get("$x/draft.txt"), "edited on b\n", 'edit comes back'); ok(!-e "$x/loose/notes.txt", 'deletion too'); is(git($x, 'log --format=%s'), "second\nfirst", 'commit too'); is(git($x, 'rev-parse --abbrev-ref HEAD'), 'feature', 'and the branch');
    is(git($x, 'status --porcelain'), git($y, 'status --porcelain'), 'same status again'); like($o, qr/saved in .*sync-kept/, 'replaced files are kept'); is(git($x, 'fsck 2>&1 | grep -ciE "missing|corrupt|broken"'), '0', 'repository is sound');

    put("$x/draft.txt", "older edit on a\n"); old("$x/draft.txt", 100); put("$y/draft.txt", "newer edit on b\n"); old("$y/draft.txt", 50); put("$x/only-a.txt", "a\n");
    sync($a); $o = sync($b); like($o, qr/differed on both/, 'both edited: says so'); is(get("$y/draft.txt"), "newer edit on b\n", 'latest edit wins'); is(get("$y/only-a.txt"), "a\n", 'other edits still arrive');
    my $kept = ''; File::Find::find({ no_chdir => 1, wanted => sub { $kept .= get($_) if -f } }, "$b->{dir}/sessionferry-files/sync-kept"); like($kept, qr/older edit on a/, 'the other edit is saved');
    sync($a); is(get("$x/draft.txt"), "newer edit on b\n", 'both end up the same');

    put("$x/ca.txt", "ca\n"); git($x, 'add ca.txt'); git($x, 'commit -qm on-a'); put("$y/cb.txt", "cb\n"); git($y, 'add cb.txt'); git($y, 'commit -qm on-b');
    sync($a); $o = sync($b); like($o, qr/different commits on both computers/, 'both committed: says so'); is(git($y, 'log -1 --format=%s'), 'on-b', 'your commit stays');
    my ($other) = git($y, 'for-each-ref --format="%(refname:short) %(subject)" refs/remotes') =~ /^(\S+) on-a$/m; ok($other, 'their commit is there too'); is(git($y, "merge -q --no-edit $other"), '', 'and merges');
    sync($b); sync($a); is(git($x, 'log --format=%s | sort | tail -5'), git($y, 'log --format=%s | sort | tail -5'), 'the merge goes back'); is(get("$x/cb.txt"), "cb\n", 'with its files'); is(git($x, 'status --porcelain'), git($y, 'status --porcelain'), 'same status');

    # A computer that already has an older copy of the project, never synced.
    my $c = real_computer($here eq 'windows' ? 'macos' : $here, $drive); my $z = $c->{code}; make_path(dirname($z)); system("cp -rp '$x' '$z'"); git($z, 'reset -q --hard HEAD~1'); put("$z/draft.txt", "from the zip\n"); old("$z/draft.txt", 9999); put("$z/mine.txt", "only here\n");
    start($c, $S2, 'Two'); sync($c); is(git($z, 'rev-parse HEAD'), git($x, 'rev-parse HEAD'), 'older copy catches up'); is(get("$z/draft.txt"), "newer edit on b\n", 'newer file taken'); is(get("$z/mine.txt"), "only here\n", 'its own file stays');
} }

check 'code: two changes within one second' => sub {    # same size and same date: only reading it again shows the second one
    my $drive = shared();
    my $a = real_computer($here, $drive); my $b = real_computer($here eq 'windows' ? 'macos' : $here, $drive); start($a, $S1, 'One');
    my $at = time + 60; my @f = map { ["$_->{code}/f.txt", "$_->{pr}/" . enc($_->{app}) . '/memory/n.md'] } $a, $b;
    for my $text ("one\n", "two\n") { for (@{ $f[0] }) { put($_, $text); utime $at, $at, $_ } sync($a) }
    sync($b); is(get($f[1][0]), "two\n", 'file: the second one arrives'); is(get($f[1][1]), "two\n", 'memory note too');
};

check 'code: left out when asked, and refused where it is unsafe' => sub {
    my $drive = shared();
    my $a = real_computer($here, $drive, '--no-code'); start($a, $S1, 'One'); put("$a->{code}/secret.txt", 'x'); my $o = sync($a); unlike($o, qr/code/i, '--no-code sends no code');
    my $d = shared(); my $s = real_computer($here, $d); start($s, $S1, 'One'); put("$s->{code}/f.txt", "theirs\n"); sync($s);
    my $t = real_computer($here eq 'windows' ? 'macos' : $here, $d); make_path("$t->{dir}/elsewhere", "$t->{dir}/code"); symlink "$t->{dir}/elsewhere", $t->{code};
    SKIP: { skip 'no symlinks here', 1 unless -l $t->{code}; sync($t); ok(1, 'a linked project folder does no harm') }
};

check 'repo: GitHub sign-in' => sub {    # with a stand-in for GitHub and its gh tool
    my $hub = "$tmp/hub" . ++$n; my $data = "$hub/sessionferry-test/sessionferry-data.git"; make_path("$hub/bin");
    put("$hub/bin/gh", <<"GH"); chmod 0755, "$hub/bin/gh";
#!/bin/sh
echo "\$*" >> '$hub/log'
case "\$*" in
  "api user"*) [ -e '$hub/signed-in' ] && echo sessionferry-test ;;
  "repo view"*) [ -d '$data' ] && cat '$hub/visibility' ;;
  "repo create"*) git init -q --bare '$data' ;;
esac
GH
    chomp(my $base = $^O =~ /^(?:cygwin|msys)$/ ? `cygpath -m '$hub'` : $hub);
    local @ENV{qw(PATH GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0)} = ("$hub/bin:$ENV{PATH}", 1, "url.$base/.insteadOf", 'https://github.com/');
    my ($a, $b) = map { computer($_) } qw(windows macos); start($a, $S1, 'One');
    my ($rc, $o) = run($a, 'sync-setup', '--github'); is($rc, 1, 'not signed in stops'); like($o, qr/gh auth login/, 'and says how');
    put("$hub/signed-in", ''); put("$hub/visibility", "PRIVATE\n");
    ($rc, $o) = run($a, 'sync-setup', '--github'); is($rc, 0, 'works once signed in') or diag $o; like(get("$hub/log"), qr/repo create sessionferry-test\/sessionferry-data --private/, 'makes a private repository');
    sync($a); ($rc, $o) = run($b, 'sync-setup', '--github'); is($rc, 0, 'second computer') or diag $o; is(() = get("$hub/log") =~ /repo create/g, 1, 'uses the same repository');
    sync($b); is(scalar(talks($b)), 1, 'and gets the session');
    # The two everyday commands, on computers where nothing is set up yet.
    my ($p, $q) = map { computer($_) } qw(windows macos); start($p, $S2, 'Two');
    ($rc, $o) = run($p, 'push', '--no-code'); is($rc, 0, 'push sets itself up and sends') or diag $o; like($o, qr/Sync is set up.*Sent:/s, 'in one go');
    ($rc, $o) = run($q, 'pull', '--no-code', '--ignore-running'); is($rc, 0, 'pull sets itself up and receives') or diag $o; is(said(talk_file($q, $S2)), 'Two begins', 'the chat is there');
    my $copy = "$q->{dir}/sessionferry-files/sessionferry.pl"; put($copy, "# an older version\n"); say_in($p, $S2, 'more');
    ($rc, $o) = run($p, 'push'); is($rc, 0, 'push again') or diag $o; unlike($o, qr/Sync is set up|Sent code/, 'no second setup, and --no-code is remembered');
    ($rc, $o) = run($q, 'pull', '--ignore-running'); is($rc, 0, 'pull again') or diag $o; is(said(talk_file($q, $S2)), 'Two begins|more', 'brings the news'); is(get($copy), get($tool), 'and updates its own copy');
    put("$hub/visibility", "PUBLIC\n"); my $c = computer('linux'); ($rc, $o) = run($c, 'sync-setup', '--github'); is($rc, 1, 'public repository refused'); like($o, qr/isn't private/, 'and says why');
};
check 'repo: contents and problems' => sub {
    my $repo = git_repo();
    my $git = sub { my $o = `git --git-dir='$repo' @_ 2>&1`; $o };
    my $a = computer('windows', $repo); start($a, $S1, 'Zebra secret'); sync($a);
    is($git->('for-each-ref --format="%(refname:short)"') =~ tr/\n//, 2, 'one branch for the key, one for this computer');
    my $all = join '', map { $git->("log -p --binary --format=full $_") . $git->("ls-tree -r $_") } split /\n/, $git->('for-each-ref --format="%(refname)"');
    unlike($all, qr/zebra|my.app|ann\b|\Q$S1\E|correct horse|\@(?!localhost)\w+\.\w/i, 'no text, names, folders, ids or email addresses');
    my ($branch) = $git->('for-each-ref --format="%(refname:short)"') =~ /(device-\w+)/;
    for (1 .. 3) { say_in($a, $S1, "more $_"); sync($a) }
    is($git->("rev-list --count $branch"), "1\n", 'only the latest version is kept');
    my $tip = $git->("rev-parse $branch"); sync($a); is($git->("rev-parse $branch"), $tip, 'no upload without a change');

    my $b = computer('macos', $repo);
    { local $ENV{SESSIONFERRY_PASSPHRASE} = 'wrong wrong wrong'; my ($rc, $o) = run($b, 'sync', '--ignore-running'); is($rc, 1, 'wrong passphrase refused'); like($o, qr/Wrong passphrase/, 'says so') }
    sync($b); is(said(talk_file($b, $S1)), 'Zebra secret begins|more 1|more 2|more 3', 'arrives');
    rename $repo, "$repo-away"; say_in($b, $S1, 'offline'); my ($rc, $o) = run($b, 'sync', '--ignore-running'); is($rc, 1, 'no connection stops'); like($o, qr/Couldn't reach/, 'and says so');
    rename "$repo-away", $repo; sync($b); sync($a); like(said(talk_file($a, $S1)), qr/offline$/, 'and nothing was lost');

    my $again = git_repo(); ($rc, $o) = run($a, 'sync-setup', '--repo', $again); is($rc, 0, 'can move to another repository') or diag $o; sync($a); sync(my $c = computer('linux', $again)); is(scalar(talks($c)), 1, 'which then has everything');
    for ('https://ann:token@github.com/x/y.git', '--upload-pack=x', 'ext::sh -c x') { ($rc, $o) = run($c, 'sync-setup', "--repo=$_"); is($rc, 1, "refused: $_") }
};

done_testing;
