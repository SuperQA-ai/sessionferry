#!/usr/bin/env perl
# Moves made-up sessions between imitated computers. Needs nothing beyond core Perl, tar and git.
use strict; use warnings;
use Cwd qw(abs_path); use File::Basename qw(dirname); use File::Path qw(make_path); use File::Temp qw(tempdir);
use Archive::Tar; use JSON::PP; use Test::More;

my $tool = abs_path(dirname(__FILE__) . '/../plugins/sessionferry/scripts/sessionferry.pl');
my $tmp  = tempdir(CLEANUP => 1);
my ($ACC, $ORG, $OTHER) = map { my $c = $_; join '-', map { $c x $_ } 8, 4, 4, 4, 12 } qw(a b c);
my ($S1, $S2, $S3) = map { my $c = $_; join '-', map { $c x $_ } 8, 4, 4, 4, 12 } qw(1 2 3);
my %APP = (macos => 'Library/Application Support/Claude', linux => '.config/Claude', windows => 'AppData/Roaming/Claude');
my $n = 0;
sub check { my ($name, $code) = @_; subtest($name, $code) if !@ARGV || grep { $name =~ /$_/ } @ARGV }    # perl tests/move.t "^linux" runs only those

sub enc { my $s = shift; $s =~ s/[^A-Za-z0-9]/-/g; $s }
sub put { my ($p, $d) = @_; make_path(dirname($p)); open my $f, '>:raw', $p or die "$p: $!"; print $f $d; close $f }
sub get { my $p = shift; open my $f, '<:raw', $p or return undef; local $/; <$f> }
sub js  { JSON::PP->new->utf8->canonical->encode(shift) }
sub computer { my ($os, $home) = @_; my $d = "$tmp/pc" . ++$n; make_path("$d/$APP{$os}"); return { os => $os, home => $home, dir => $d, store => "$d/$APP{$os}/claude-code-sessions" } }
sub run {
    my ($pc, @a) = @_;
    local %ENV = (%ENV, SESSIONFERRY_OS => $pc->{os}, SESSIONFERRY_HOME => $pc->{dir}, SESSIONFERRY_NATIVE_HOME => $pc->{home});
    delete @ENV{qw(CLAUDE_CONFIG_DIR XDG_CONFIG_HOME)};
    my $pid = open(my $p, '-|') // die;
    if (!$pid) { open STDERR, '>&', \*STDOUT; exec $^X, $tool, @a }
    local $/; my $o = <$p>; close $p;
    return ($? >> 8, $o // '');
}
sub talk { my ($cwd, $id) = @_; return js({ type => 'user', cwd => $cwd, sessionId => $id, message => { content => "run it in $cwd, \"cwd\":\"$cwd\" \x{e9}" } }) . "\n" }
sub fill {
    my $pc = shift;
    my $s = $pc->{os} eq 'windows' ? '\\' : '/';
    my ($a, $b) = ("$pc->{home}${s}code${s}my.app", $pc->{os} eq 'windows' ? 'D:\\work' : '/srv/work');
    my $pr = "$pc->{dir}/.claude/projects";
    put("$pr/" . enc($a) . "/$S1.jsonl", talk($a, $S1) . talk("$a${s}src", $S1) . ($pc->{os} eq 'windows' ? talk('/c/Users/ann/code/my.app/lib', $S1) : ''));
    put("$pr/" . enc($a) . "/$S1/subagents/agent-1.jsonl", talk($a, $S1));
    put("$pr/" . enc($a) . "/memory/MEMORY.md", "- note\n");
    put("$pr/" . enc($b) . "/$S2.jsonl", talk($b, $S2));
    for ([$S1, $a, 'First'], [$S2, $b, 'Second']) {
        my ($id, $cwd, $t) = @$_;
        put("$pc->{store}/$ACC/$ORG/local_$id.json", js({ sessionId => "local_$id", cliSessionId => $id, cwd => $cwd, originCwd => $cwd, title => $t,
            createdAt => 1793210394368, isArchived => JSON::PP::false, folderPlace => { cwd => $cwd }, shellFolders => ["$cwd${s}src"],
            permissionMode => 'bypassPermissions', promptAppendSnapshot => { append => 'old computer' } }));
    }
    return ($a, $b);
}
sub export_from { my ($pc, @a) = @_; my $f = "$tmp/bundle" . ++$n . '.tar.gz'; my ($rc, $o) = run($pc, 'export', '--out', $f, @a); is($rc, 0, "export from $pc->{os}") or diag $o; return ($f, $o) }
sub import_to {
    my ($pc, $f, @a) = @_;
    my ($rc, $o) = run($pc, 'plan', '--bundle', $f, @a);
    return ($rc, $o) if $rc;
    return run($pc, 'finish', '--plan', "$pc->{dir}/sessionferry-files/plan.json", '--ignore-running');
}

my %HOME = (windows => 'C:\\Users\\ann', macos => '/Users/ann.b', linux => '/home/ann');
for my $from (qw(windows macos linux)) { for my $to (qw(windows macos linux)) { check "$from to $to" => sub {
    my $src = computer($from, $HOME{$from});
    my ($a, $b) = fill($src);
    my $dst = computer($to, $to eq 'windows' ? 'C:\\Users\\bob' : $to eq 'macos' ? '/Users/bob' : '/home/bob');
    put("$dst->{dir}/.claude/settings.json", '{"theme":"light"}');
    my ($f) = export_from($src);
    my $s = $to eq 'windows' ? '\\' : '/';
    my ($na, $nb) = ("$dst->{home}${s}code${s}my.app", $to eq 'windows' ? 'E:\\jobs' : '/opt/jobs');
    my ($rc, $o) = import_to($dst, $f, '--map', "$b=$nb");
    is($rc, 0, 'import') or diag $o;
    my $pr = "$dst->{dir}/.claude/projects";
    my @l = map { decode_json($_) } split /\n/, get("$pr/" . enc($na) . "/$S1.jsonl") // '';
    is($l[0]{cwd}, $na, 'project folder converted');
    is($l[1]{cwd}, "$na${s}src", 'subfolder converted');
    is($l[2]{cwd}, "$na${s}lib", 'Git Bash folder converted') if $from eq 'windows';
    is($l[0]{message}{content}, "run it in $a, \"cwd\":\"$a\" \x{e9}", 'what was said is unchanged');
    is(decode_json(get("$pr/" . enc($na) . "/$S1/subagents/agent-1.jsonl") // '{}')->{cwd}, $na, 'subagent conversation converted');
    is(get("$pr/" . enc($na) . '/memory/MEMORY.md'), "- note\n", 'memory notes moved');
    ok(-f "$pr/" . enc($nb) . "/$S2.jsonl", '--map used for the second project');
    my $raw = get("$dst->{store}/$ACC/$ORG/local_$S1.json") // '{}';
    my $r = decode_json($raw);
    is_deeply([@$r{qw(cwd originCwd title)}, $r->{folderPlace}{cwd}, $r->{shellFolders}[0]], [$na, $na, 'First', $na, "$na${s}src"], 'app session converted');
    like($raw, qr/"createdAt":1793210394368\b/, 'numbers stay numbers');
    ok(!exists $r->{promptAppendSnapshot}, "old computer's prompt dropped");
    is($r->{permissionMode}, 'default', 'skip-all-permissions not carried over');
    is_deeply(decode_json(get("$dst->{dir}/.claude/settings.json")), { theme => 'light', cleanupPeriodDays => 3650 }, 'history protected, settings kept');
} } }

check 'running it again keeps newer work' => sub {
    my $src = computer('windows', $HOME{windows}); fill($src);
    my $dst = computer('macos', '/Users/bob');
    my ($f) = export_from($src);
    import_to($dst, $f);
    my $t = "$dst->{dir}/.claude/projects/-Users-bob-code-my-app/$S1.jsonl";
    put($t, "newer\n");
    my ($rc, $o) = import_to($dst, $f);
    is($rc, 0, 'second import'); is(get($t), "newer\n", 'conversation not overwritten');
    like($o, qr/SKIPPED D:\\work: no new folder given/, 'unmapped project is reported');
    ok(!-e "$dst->{store}/$ACC/$ORG/local_$S2.json", 'no app session without its conversation');
};
check 'accounts' => sub {
    my $src = computer('macos', '/Users/ann'); fill($src);
    my ($f) = export_from($src);
    my $dst = computer('macos', '/Users/bob');
    put("$dst->{store}/$OTHER/$ORG/scheduled-tasks.json", '{}');
    my ($rc, $o) = import_to($dst, $f);
    is($rc, 1, 'stops for a different account'); like($o, qr/\Q$OTHER\/$ORG/, 'lists the choices');
    ok(!-e "$dst->{dir}/.claude/projects", 'nothing copied');
    ($rc, $o) = import_to($dst, $f, '--account', "$OTHER/$ORG");
    is($rc, 0, 'works once chosen') or diag $o; ok(-f "$dst->{store}/$OTHER/$ORG/local_$S1.json", 'goes to the chosen account');
};
check 'choosing projects' => sub {
    my $src = computer('linux', '/home/ann'); fill($src);
    my ($f, $o) = export_from($src, '--project', '/srv/work');
    like($o, qr/Conversations:  1 in 1 project\n/, 'only the chosen project'); unlike($o, qr/First/, 'only its app session');
};
check 'command line only' => sub {
    my $src = computer('linux', '/home/ann'); fill($src);
    my ($f) = export_from($src);
    my $dst = computer('linux', '/home/bob'); rmdir "$dst->{dir}/.config/Claude";
    my ($rc) = import_to($dst, $f); is($rc, 1, 'asks for the app first');
    ($rc) = import_to($dst, $f, '--no-app', '--no-retention'); is($rc, 0, '--no-app imports conversations');
    ok(!-e "$dst->{dir}/.claude/settings.json", '--no-retention leaves settings alone');
};
check 'with code' => sub {
    # Code is really read from disk, so the old computer here is this one.
    my $here = $^O eq 'darwin' ? 'macos' : $^O =~ /^(?:cygwin|msys)$/ ? 'windows' : 'linux';
    my $native = sub { my $d = shift; return $d if $here ne 'windows'; chomp(my $w = `cygpath -w '$d'`); $w };
    my $src = computer($here, ''); $src->{home} = $native->($src->{dir});
    my ($app) = fill($src);
    my $code = "$src->{dir}/code/my.app";
    put("$code/run.sh", "#!/bin/sh\necho hi\n"); chmod 0755, "$code/run.sh";
    put("$code/.env", "KEY=1\n"); put("$code/.env.example", "KEY=\n"); put("$code/node_modules/x/index.js", 'x');
    put("$code/inner/notes.txt", "uncommitted\n");
    local @ENV{qw(GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0)} = (1, 'core.autocrlf', 'true');
    system("cd '$code' && git init -q . && git add run.sh 2>/dev/null && git -c user.name=t -c user.email=t\@t commit -qm first");
    my $env_out; my $f;
    ($f, $env_out) = export_from($src, '--with-code');
    like($env_out, qr/WARNING.*bundle:\n[^\n]*\.env\n/s, 'secret file is listed'); unlike($env_out, qr/\.env\.example/, 'example file is not');
    like($env_out, qr/Left out.*node_modules/s, 'rebuilt folder is listed'); unlike($env_out, qr/NOT in the bundle\. These folders/, 'no warning that code is missing');

    my $dst = computer('macos', ''); $dst->{home} = $dst->{dir};
    my ($rc, $o) = import_to($dst, $f);
    is($rc, 0, 'import') or diag $o;
    my $got = "$dst->{dir}/code/my.app";
    is(get("$got/inner/notes.txt"), "uncommitted\n", 'uncommitted file moved'); is(get("$got/.env"), "KEY=1\n", '.env moved');
    ok(-x "$got/run.sh", 'script still runs'); ok(!-e "$got/node_modules", 'node_modules left out');
    delete local @ENV{qw(GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0)};
    is(`git -C '$got' config --local core.autocrlf`, "true\n", 'line-ending setting carried over');
    is(`git -C '$got' log --format=%s`, "first\n", 'git history moved');
    is(`git -C '$got' status --porcelain run.sh`, '', 'git sees no false changes');

    put("$got/inner/notes.txt", "newer\n");
    ($rc, $o) = import_to($dst, $f);
    is($rc, 0, 'again'); is(get("$got/inner/notes.txt"), "newer\n", 'existing code is never touched'); like($o, qr/Code not copied, .* already has files/, 'and says so');

    my $third = computer('linux', ''); $third->{home} = $third->{dir};
    ($rc, $o) = import_to($third, $f, '--no-code');
    is($rc, 0, '--no-code'); ok(!-e "$third->{dir}/code", 'leaves the code out');
};
check 'code that must not be packed' => sub {
    my $pc = computer('linux', ''); $pc->{home} = $pc->{dir};
    for (["$pc->{dir}", $S1], ["$pc->{dir}/.claude", $S2]) { put("$pc->{dir}/.claude/projects/" . enc($_->[0]) . "/$_->[1].jsonl", talk($_->[0], $_->[1])) }
    put("$pc->{dir}/.ssh/id_ed25519", 'private'); put("$pc->{dir}/.claude/.credentials.json", '{}');
    my ($f, $o) = export_from($pc, '--with-code');
    like($o, qr/Code NOT packed.*home folder/, 'says so'); unlike($o, qr/WARNING|worktrees/, 'no empty warnings');
    unlike(`cd '$tmp' && tar -tzf '@{[$f =~ m{([^/]+)$}]}'`, qr/id_ed25519|credentials/, 'home folder and sign-in stay out');
};
check 'unsafe bundles are refused' => sub {
    my $m = js({ format => 1, os => 'linux', home => '/home/ann', created => 'x', projects => [], records => [] });
    my $dst = computer('linux', '/home/bob');
    my $d = "$tmp/evil"; put("$d/manifest.json", $m); put("$d/projects/x/a.jsonl", "{}\n");
    {   # built by hand, so it is tested on every system
        my $t = Archive::Tar->new;
        $t->add_data('manifest.json', $m);
        $t->add_data('projects/link', '', { type => Archive::Tar::Constant::SYMLINK(), linkname => '/etc' });
        $t->write("$tmp/link.tar.gz", Archive::Tar::COMPRESS_GZIP());
        my ($rc, $o) = import_to($dst, "$tmp/link.tar.gz"); is($rc, 1, 'link refused'); like($o, qr/links or special files/, 'says why');
    }
    put("$d/other/file", 'x'); system("cd '$d' && tar -czf ../other.tar.gz manifest.json other");
    my ($rc, $o) = import_to($dst, "$tmp/other.tar.gz"); is($rc, 1, 'unexpected file refused'); like($o, qr/unsafe path/, 'says why');
    put("$d/manifest.json", js({ format => 1, os => 'linux', home => '/home/ann', created => 'x', projects => [{ dir => '../../x', cwd => '/home/ann', sessions => 1 }], records => [] }));
    system("cd '$d' && tar -czf ../dots.tar.gz manifest.json projects");
    ($rc, $o) = import_to($dst, "$tmp/dots.tar.gz"); is($rc, 1, 'escaping folder name refused');
};
done_testing;
