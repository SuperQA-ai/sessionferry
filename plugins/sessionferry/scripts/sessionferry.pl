#!/usr/bin/env perl
# sessionferry: move Claude Code sessions (desktop app and CLI) between computers.
# Core Perl only: macOS, most Linux systems and Git for Windows already include it.
#
#   sessionferry.pl scan
#   sessionferry.pl export [--out FILE] [--project PATH ...] [--with-code]
#   sessionferry.pl plan   --bundle FILE [--map OLD=NEW ...] [--no-code] [--account ACCOUNT/ORG]
#   sessionferry.pl finish --plan FILE
#   sessionferry.pl sync-setup --github | --repo URL | --folder SHARED [--map OTHER=HERE ...] [--project PATH ...]
#   sessionferry.pl sync   [--send-only]
#   sessionferry.pl push | pull      the same, setting up GitHub sync first if needed
#   sessionferry.pl app              puts an icon on the Desktop and opens the window
#
# Unofficial. It relies on how Claude stores sessions today, which is not documented.
use strict;
use warnings;
use B ();
use Digest::SHA qw(sha256_hex hmac_sha256 hmac_sha256_hex);
use Encode qw(decode encode);
use Errno ();
use Fcntl qw(:flock);
use File::Basename qw(basename dirname);
use File::Copy qw(copy);
use File::Find ();
use File::Path qw(make_path remove_tree);
use Getopt::Long qw(GetOptionsFromArray);
use IO::Compress::Gzip qw(gzip);
use IO::Uncompress::Gunzip qw(gunzip);
use JSON::PP ();
use POSIX qw(strftime);

our $VERSION = '0.6.1';
my $FORMAT    = 1;
my $KEEP_DAYS = 3650;
my $UUID      = qr/[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}/;

$| = 1;
binmode $_, ':encoding(UTF-8)' for *STDOUT, *STDERR;

# ---------------------------------------------------------------- environment
# SESSIONFERRY_* variables exist so the tests can imitate another computer.
my $OS = $ENV{SESSIONFERRY_OS}
    || ($^O eq 'darwin' ? 'macos' : $^O =~ /^(?:cygwin|msys|MSWin32)$/ ? 'windows' : 'linux');

sub phys { my $p = shift; $p =~ s{\\}{/}g if $^O =~ /^(?:cygwin|msys|MSWin32)$/; return $p }
sub chars { my $s = shift; my $c = eval { decode('UTF-8', $s, Encode::FB_CROAK | Encode::LEAVE_SRC) }; return defined $c ? $c : $s }
sub bytes { return encode('UTF-8', shift) }

# Where files are on disk (bytes), and how Claude spells that folder in its own files (characters).
my $HOME = phys($ENV{SESSIONFERRY_HOME} || ($OS eq 'windows' && $ENV{USERPROFILE}) || $ENV{HOME} || die "HOME is not set\n");
my $NATIVE_HOME = chars($ENV{SESSIONFERRY_NATIVE_HOME} || ($OS eq 'windows' && $ENV{USERPROFILE}) || $HOME);
my $WORK = "$HOME/sessionferry-files";

my %opt = (map => [], project => [], retention => 1, code => 1);
my $cmd = shift @ARGV // 'help';
GetOptionsFromArray(\@ARGV, \%opt,
    'out=s', 'bundle=s', 'plan=s', 'account=s', 'claude-dir=s', 'app-dir=s',
    'map=s@', 'project=s@', 'retention!', 'no-app', 'with-code', 'code!', 'ignore-running', 'folder=s', 'repo=s', 'github', 'send-only', 'wait', 'progress', 'passphrase-stdin', 'no-open', 'unlock') or exit 2;

my $CLAUDE = phys($opt{'claude-dir'} || $ENV{CLAUDE_CONFIG_DIR} || "$HOME/.claude");

sub shown { my $p = chars(shift); return $OS eq 'windows' ? canon($p, 1) : $p }
sub stop { print STDERR "\nSTOPPED: ", @_, "\n"; exit 1 }
sub say_ { print @_, "\n" }

# ---------------------------------------------------------------- small helpers
sub slurp { my $p = shift; open my $f, '<:raw', $p or die "$p: $!\n"; local $/; my $d = <$f>; close $f; return $d }

sub spew {    # write a complete file or nothing
    my ($p, $data) = @_;
    my $tmp = "$p.sessionferry-tmp";
    open my $f, '>:raw', $tmp or die "$tmp: $!\n";
    print {$f} $data or die "$tmp: $!\n";
    close $f or die "$tmp: $!\n";
    rename $tmp, $p or die "$p: $!\n";
}

sub from_json { return JSON::PP->new->utf8->decode(shift) }
sub to_json   { return JSON::PP->new->utf8->canonical->encode(shift) }
sub pretty    { return JSON::PP->new->utf8->canonical->pretty->encode(shift) }
sub list_dir  { my $d = shift; opendir my $h, $d or return; my @e = sort grep { !/^\.\.?$/ } readdir $h; closedir $h; return @e }
sub plural    { my ($n, $w) = @_; return "$n $w" . ($n == 1 ? '' : 's') }

# Claude names a project's history folder after its path: every other character becomes "-".
sub enc { my $s = shift; $s =~ s/([^A-Za-z0-9])/ord($1) > 0xFFFF ? '--' : '-'/ge; return $s }

# ---------------------------------------------------------------- path conversion
sub is_win_path { return $_[0] =~ m{^(?:[A-Za-z]:|\\\\)} }

sub canon {    # one spelling per folder: C:\x for C:/x and Git Bash's /c/x
    my ($p, $win) = @_;
    if ($win) { $p =~ s{^/([A-Za-z])(?=/|$)}{\U$1\E:}; $p =~ s{/}{\\}g if is_win_path($p); }
    $p =~ s{(?<=[^\\/])[\\/]+$}{};
    return $p;
}
sub key { my ($p, $win) = @_; $p = canon($p, $win); $p =~ tr/A-Z/a-z/ if $win; return $p }
sub under {
    my ($p, $root, $win) = @_;
    my ($a, $b) = (key($p, $win), key($root, $win));
    my $sep = $win ? '\\' : '/';
    return $a eq $b || index($a, $b . $sep) == 0;
}

sub mapper {    # longest matching folder wins; undef when nothing matches
    my ($maps, $win) = @_;
    my @m = sort { length $b->[0] <=> length $a->[0] } map { [canon($_->[0], $win), canon($_->[1], is_win_path($_->[1]))] } @$maps;
    return sub {
        my $p = shift;
        for my $m (@m) {
            next unless under($p, $m->[0], $win);
            my $tail = substr canon($p, $win), length $m->[0];
            $tail =~ s{\\}{/}g if $win;
            $tail =~ s{/}{\\}g if is_win_path($m->[1]);
            return $m->[1] . $tail;
        }
        return undef;
    };
}

# ---------------------------------------------------------------- finding Claude's files
sub app_dirs {
    return phys($opt{'app-dir'}) if $opt{'app-dir'};
    my @c;
    if ($OS eq 'macos') { @c = ("$HOME/Library/Application Support/Claude") }
    elsif ($OS eq 'linux') { @c = (($ENV{XDG_CONFIG_HOME} || "$HOME/.config") . '/Claude') }
    else {
        my $roam  = phys($ENV{SESSIONFERRY_HOME} ? "$HOME/AppData/Roaming" : $ENV{APPDATA}      || "$HOME/AppData/Roaming");
        my $local = phys($ENV{SESSIONFERRY_HOME} ? "$HOME/AppData/Local"   : $ENV{LOCALAPPDATA} || "$HOME/AppData/Local");
        push @c, "$roam/Claude";
        push @c, map { "$local/Packages/$_/LocalCache/Roaming/Claude" } grep { /^Claude_/ } list_dir("$local/Packages");
        push @c, map { "$local/Claude-Data/$_" } grep { /^claude_/i } list_dir("$local/Claude-Data");
    }
    my (%seen, @found);
    for my $d (@c) {
        next unless -d $d;
        my @s = stat _;
        next if $s[1] && $seen{"$s[0]:$s[1]"}++;    # the same folder reached two ways
        push @found, $d;
    }
    # Prefer the folder that already holds sessions.
    return sort { (-d "$b/claude-code-sessions" ? 1 : 0) <=> (-d "$a/claude-code-sessions" ? 1 : 0) } @found;
}

sub accounts_in {    # [account, org] pairs that have a folder in the app
    my $store = shift;
    my @r;
    for my $a (grep { /^$UUID$/ } list_dir($store)) { push @r, map { [$a, $_] } grep { /^$UUID$/ } list_dir("$store/$a") }
    return @r;
}

sub signed_in {
    my $f = $ENV{CLAUDE_CONFIG_DIR} && -f "$CLAUDE/.claude.json" ? "$CLAUDE/.claude.json" : "$HOME/.claude.json";
    my $o = eval { from_json(slurp($f))->{oauthAccount} } || {};
    return ($o->{accountUuid}, $o->{organizationUuid});
}

sub app_running {
    return 0 if $opt{'ignore-running'};
    if ($OS eq 'macos') { return system('pgrep -xq Claude 2>/dev/null') == 0 }
    if ($OS eq 'linux') { return system('pgrep -x "claude-desktop|Claude" >/dev/null 2>&1') == 0 }
    # The command-line tool is also called claude.exe, so look at where the program lives.
    my $ps = q{@(Get-Process claude -ErrorAction SilentlyContinue | Where-Object { $_.Path -match '\\\\(WindowsApps\\\\Claude_|AnthropicClaude\\\\)' }).Count};
    open my $p, '-|', 'powershell.exe', '-NoProfile', '-NonInteractive', '-Command', $ps or return 0;
    my $n = <$p>; close $p;
    return ($n // '') =~ /^\s*[1-9]/ ? 1 : 0;
}

sub transcripts_in { my $d = shift; return grep { /\.jsonl$/ && !/^\._/ } list_dir($d) }

sub project_cwd {    # the folder a history folder belongs to, read from its conversations
    my ($dir, $name, $win) = @_;
    my $first;
    for my $f (transcripts_in($dir)) {
        open my $h, '<:raw', "$dir/$f" or next;
        my $n = 0;
        while (my $l = <$h>) {
            next unless $l =~ /"cwd"\s*:\s*("(?:[^"\\]++|\\.)*+")/;
            my $c = eval { JSON::PP->new->utf8->allow_nonref->decode($1) } // next;
            $c = canon($c, $win);
            if (enc($c) eq $name) { close $h; return $c }
            $first //= $c;
            last if ++$n > 500;
        }
        close $h;
    }
    return $first;
}

sub has_files { my $d = shift; for (list_dir($d)) { return 1 if -f "$d/$_" || !-l "$d/$_" && -d _ && has_files("$d/$_") } return 0 }

sub inventory {
    my $win = $OS eq 'windows';
    my (@projects, @records);
    my ($app) = app_dirs();
    my $store = $app ? "$app/claude-code-sessions" : undef;
    if ($store && !$opt{'no-app'}) {
        for my $ao (accounts_in($store)) {
            my ($a, $o) = @$ao;
            for my $f (grep { /^local_$UUID\.json$/ } list_dir("$store/$a/$o")) {
                my $path = "$store/$a/$o/$f";
                my $d = eval { from_json(slurp($path)) };
                if (!$d || ref $d ne 'HASH' || !$d->{cliSessionId}) { say_("  ! unreadable session record, left out: $f"); next }
                push @records, { path => $path, account => $a, org => $o, file => $f, title => $d->{title} // '(untitled)',
                    cwd => $d->{cwd}, cli => $d->{cliSessionId}, archived => $d->{isArchived} ? 1 : 0 };
            }
        }
    }
    my %by_dir = map { (enc(canon($_->{cwd} // '', $win)) => canon($_->{cwd} // '', $win)) } @records;
    for my $name (list_dir("$CLAUDE/projects")) {
        my $dir = "$CLAUDE/projects/$name";
        next if -l $dir || !-d $dir || !has_files($dir);
        push @projects, { dir => $name, path => $dir, cwd => $by_dir{$name} // project_cwd($dir, $name, $win), sessions => scalar(transcripts_in($dir)) };
    }
    if (my @want = map { chars($_) } @{ $opt{project} }) {
        my $keep = sub { my $c = shift; return defined $c && grep { under($c, $_, $win) } @want };
        @projects = grep { $keep->($_->{cwd}) } @projects;
        @records  = grep { $keep->($_->{cwd}) } @records;
    }
    if (my @leave = @{ $opt{leave} || [] }) {    # folders that stay on this computer
        my $gone = sub { my $c = shift; return defined $c && grep { under($c, $_, $win) } @leave };
        @projects = grep { !$gone->($_->{cwd}) } @projects;
        @records  = grep { !$gone->($_->{cwd}) } @records;
    }
    return { app => $app, projects => \@projects, records => \@records };
}

# ---------------------------------------------------------------- code that isn't safe elsewhere
sub git_out { my ($d, @a) = @_; open my $p, '-|', 'git', '-C', $d, @a or return; my @l = <$p>; close $p; chomp @l; return @l }

sub code_warnings {
    my $inv = shift;
    my (%seen, @out, @loose);
    for my $p (@{ $inv->{projects} }) {
        next unless defined $p->{cwd};
        my $d = phys(bytes($p->{cwd}));
        next if !-d $d || key($p->{cwd}, $OS eq 'windows') eq key($NATIVE_HOME, $OS eq 'windows');
        my ($top) = -e "$d/.git" ? ($d) : ();
        my @kids = $top ? () : map { "$d/$_" } grep { !/^\./ && -d "$d/$_" } list_dir($d);
        # A folder that only holds repositories is reported one repository at a time.
        my @check = (grep { -e "$_/.git" } @kids) ? @kids : ($d);
        for my $c (splice @check, 0, 50) {
            next if $seen{$c}++;
            my $show = shown($c);
            next if grep { index("$c/", "$_/") == 0 } @loose;
            if (!-e "$c/.git") { push @loose, $c; push @out, "$show: not in git, so copy it yourself"; next }
            my @w;
            my $n = () = git_out($c, 'status', '--porcelain');
            push @w, plural($n, 'uncommitted change') if $n;
            if (!git_out($c, 'remote')) { push @w, 'no remote' }
            else { my $u = () = git_out($c, 'log', '--branches', '--not', '--remotes', '--oneline'); push @w, plural($u, 'unpushed commit') if $u }
            push @out, "$show: " . join(', ', @w) if @w;
        }
    }
    return @out;
}

sub show_inventory {
    my $inv = shift;
    my $n = 0; $n += $_->{sessions} for @{ $inv->{projects} };
    say_("This computer:  $OS, home folder $NATIVE_HOME");
    say_("Claude app:     ", $inv->{app} ? shown($inv->{app}) : 'not found (command-line sessions only)');
    say_("Conversations:  $n in ", plural(scalar @{ $inv->{projects} }, 'project'));
    say_("App sessions:   ", scalar @{ $inv->{records} });
    say_("\nProjects:");
    say_("  ", $_->{cwd} // "(folder unknown) $_->{dir}", '  [', plural($_->{sessions}, 'conversation'), ']') for @{ $inv->{projects} };
    if (@{ $inv->{records} }) { say_("\nApp sessions:"); say_("  $_->{title}", $_->{archived} ? '  (archived)' : '') for @{ $inv->{records} } }
    if (!$opt{'with-code'} and my @w = code_warnings($inv)) {
        say_("\nYour code is NOT in the bundle. These folders have work that may exist only on this computer:");
        say_("  $_") for @w;
    }
}

# ---------------------------------------------------------------- code (only with --with-code)
# Left behind because the project's own tools recreate them, often differently on another system.
my %REBUILT = map { $_ => 1 } qw(node_modules .venv .next __pycache__ .gradle .tox .mypy_cache .pytest_cache);

sub code_roots {    # project folders to pack; one inside another is packed once
    my $inv = shift;
    my $win = $OS eq 'windows';
    my (@in, @not);
    for my $c (sort { length $a <=> length $b } grep { defined } (map { $_->{cwd} } @{ $inv->{projects} }), @{ $opt{extra} || [] }) {
        next if grep { under($c, $_, $win) } @{ $opt{leave} || [] };
        next if !-d phys(bytes($c)) || grep { under($c, $_, $win) } @in;
        if ($c eq '/' || under($NATIVE_HOME, $c, $win) || under($c, "$NATIVE_HOME/.claude", $win)) { push @not, $c }
        else { push @in, $c }
    }
    return (\@in, \@not);
}

sub survey_code {
    my ($dir, @avoid) = @_;
    my %s = (files => [], bytes => 0, links => 0, rebuilt => [], secrets => [], repos => [], worktrees => []);
    File::Find::find({ no_chdir => 1, follow => 0, wanted => sub {
        my $p = $File::Find::name;
        my $b = basename($p);
        if (-l $p) { $s{links}++; return }
        if (-d _) {
            return if $p eq $dir;
            if ($REBUILT{$b} || $b eq 'venv' && -e "$p/pyvenv.cfg") { push @{ $s{rebuilt} }, $p; $File::Find::prune = 1 }
            elsif (grep { $p eq $_ } @avoid) { $File::Find::prune = 1 }
            return;
        }
        return if !-f _ || $b eq '.DS_Store' || $b =~ /^\._/ || grep { $p eq $_ } @avoid;
        push @{ $s{files} }, substr $p, length($dir) + 1;
        $s{bytes} += -s _;
        if ($p =~ m{^(.*)/\.git/config$}) {
            push @{ $s{repos} }, $1;
            push @{ $s{secrets} }, $p if (eval { slurp($p) } // '') =~ m{://[^/\s:@]*:[^/\s@]+@};    # a token in a remote's address
        }
        elsif ($b eq '.git') { push @{ $s{worktrees} }, dirname($p) if (eval { slurp($p) } // '') =~ m{^gitdir:\s*(?:/|[A-Za-z]:)} }
        elsif ($p !~ m{/\.git/} && ($b =~ /\.env(?:\.[\w-]+)*$/i && $b !~ /\.(?:example|sample|template|dist)$/i
            || $b =~ /\.(?:pem|key|p12|pfx|jks|keystore)$/i || $b =~ /^id_(?:rsa|dsa|ecdsa|ed25519)$/ || $b =~ /^(?:credentials|service-?account.*)\.json$/i)) {
            push @{ $s{secrets} }, $p;
        }
    } }, $dir);
    return \%s;
}

sub copy_code_file {    # like copy_file, and scripts stay runnable
    my ($from, $to) = @_;
    copy_file($from, $to);
    chmod((stat $from)[2] & 0777, $to);
    return 1;
}

sub some { my @l = @_; my $more = @l - 20; return ((map { '  ' . shown($_) } splice @l, 0, 20), $more > 0 ? "  and $more more" : ()) }

sub pack_code {    # returns what the manifest says about it
    my ($inv, $stage, @avoid) = @_;
    my ($in, $not) = code_roots($inv);
    my (@code, %all);
    my $umask = umask 022;    # code keeps ordinary folder permissions; the folder around it is private
    for my $root (@$in) {
        my $dir = phys(bytes($root));
        my $s = survey_code($dir, @avoid);
        say_(sprintf "Packing code: %s  [%d files, %.1f MB]", $root, scalar @{ $s->{files} }, $s->{bytes} / 1e6);
        my $id = scalar @code;
        make_path("$stage/code/$id");
        for my $f (@{ $s->{files} }) {
            next if eval { copy_code_file("$dir/$f", "$stage/code/$id/$f") };
            die $@ if $!{ENOSPC};
            unlink "$stage/code/$id/$f";
            push @{ $all{unread} }, "$dir/$f";
        }
        # Git for Windows usually converts line endings through a setting that lives outside the
        # repository. Without it, git on the new computer would call nearly every file changed.
        my @crlf = grep { ((git_out($_, 'config', 'core.autocrlf'))[0] // '') eq 'true' && !git_out($_, 'config', '--local', 'core.autocrlf') } @{ $s->{repos} };
        push @code, { id => $id, root => $root, files => scalar @{ $s->{files} }, bytes => $s->{bytes},
            crlf => [map { chars(length $_ > length $dir ? substr($_, length($dir) + 1) : '.') } @crlf] };
        for my $k (qw(rebuilt secrets worktrees)) { push @{ $all{$k} }, @{ $s->{$k} } if @{ $s->{$k} } }
        $all{links} += $s->{links};
    }
    umask $umask;
    if ($all{secrets}) { say_("\nWARNING: these files usually hold passwords or keys, and they ARE in the bundle:"); say_($_) for some(@{ $all{secrets} }) }
    if ($all{unread})  { say_("\nWARNING: these files couldn't be read and are NOT in the bundle:"); say_($_) for some(@{ $all{unread} }) }
    if ($all{rebuilt}) { say_("\nLeft out, because your tools recreate them (npm install, pip install and so on):"); say_($_) for some(@{ $all{rebuilt} }) }
    if ($all{worktrees}) { say_("\nThese are git worktrees. On the new computer, run  git worktree repair  in the main repository:"); say_($_) for some(@{ $all{worktrees} }) }
    say_("\nLeft out ", plural($all{links}, 'symbolic link'), ". In a git repository,  git status  shows them as deleted and  git restore  brings them back.") if $all{links};
    say_("\nCode NOT packed, because this is your home folder or Claude's own: $_") for @$not;
    return \@code;
}

sub code_plan {    # where packed code goes; a folder with files in it is never touched
    my ($m, $conv) = @_;
    return [] unless $opt{code};
    return [map {
        my $new = $conv->($_->{root});
        my $d = defined $new ? phys(bytes($new)) : undef;
        +{ %$_, new => $new, why => !defined $d ? 'no new folder given' : -d $d ? (list_dir($d) ? "$new already has files" : undef) : -e $d ? "$new already exists" : undef }
    } sort { length $a->{root} <=> length $b->{root} } @{ $m->{code} || [] }];
}

sub place_code {
    my ($from, $c) = @_;
    my $to = phys(bytes($c->{new}));
    make_path(dirname($to));
    rmdir $to if -d $to;
    if (!rename $from, $to) {    # another disk: copy beside it first, so a half-finished copy is never mistaken for your code
        my $tmp = "$to.sessionferry-tmp";
        remove_tree($tmp);
        make_path($tmp);
        copy_tree($from, $tmp, \&copy_code_file);
        rename $tmp, $to or die "$to: $!\n";
    }
    return if $OS eq 'windows';
    for my $r (@{ $c->{crlf} || [] }) {
        my $f = "$to/" . bytes($r) . '/.git/config';
        next unless -f $f && !-l $f;
        open my $h, '>>:raw', $f or next;
        print {$h} "\n[core]\n\tautocrlf = true\n";
        close $h;
    }
}

# ---------------------------------------------------------------- export
sub copy_tree {    # regular files only, never through links; returns number of files copied
    my ($src, $dst, $each) = @_;
    my $n = 0;
    File::Find::find({ no_chdir => 1, follow => 0, wanted => sub {
        my $p = $File::Find::name;
        return if -l $p || !-f _ || basename($p) =~ /^\._|^\.DS_Store$/;
        my $to = $dst . substr $p, length $src;
        $n += $each->($p, $to);
    } }, $src) if -d $src;
    return $n;
}

sub copy_file {
    my ($from, $to) = @_;
    make_path(dirname($to));
    my @s = stat $from;
    copy($from, $to) or die "$from: $!\n";
    utime $s[8], $s[9], $to;
    return 1;
}

sub run_export {
    my $inv = inventory();
    stop("No Claude Code sessions found in ", chars($CLAUDE)) unless @{ $inv->{projects} };
    umask 077;    # conversations are private
    my $out = $opt{out} ? phys($opt{out}) : "$WORK/sessionferry-" . strftime('%Y%m%d-%H%M%S', localtime) . '.tar.gz';
    stop(chars($out), " already exists") if -e $out;
    make_path(dirname($out));
    show_inventory($inv);
    say_("\nPacking...");
    my $stage = "$out.stage";
    remove_tree($stage);
    make_path("$stage/projects");
    my $ok = eval {
        copy_tree($_->{path}, "$stage/projects/$_->{dir}", \&copy_file) for @{ $inv->{projects} };
        copy_file($_->{path}, "$stage/records/$_->{account}/$_->{org}/$_->{file}") for @{ $inv->{records} };
        copy_file("$CLAUDE/CLAUDE.md", "$stage/CLAUDE.md") if -f "$CLAUDE/CLAUDE.md";
        my $code = $opt{'with-code'} ? pack_code($inv, $stage, $out, $stage, $WORK) : [];
        spew("$stage/manifest.json", pretty({
            format => $FORMAT, tool => $VERSION, os => $OS, home => $NATIVE_HOME,
            app_dir => $inv->{app} ? chars($inv->{app}) : undef, created => strftime('%Y-%m-%dT%H:%M:%SZ', gmtime),
            code => $code,
            projects => [map { { dir => $_->{dir}, cwd => $_->{cwd}, sessions => $_->{sessions} } } @{ $inv->{projects} }],
            records  => [map { my $r = $_; +{ map { $_ => $r->{$_} } qw(account org file title cwd cli archived) } } @{ $inv->{records} }],
        }));
        tar_in($stage, '-czf', '../' . basename($out), 'manifest.json', grep { $_ ne 'manifest.json' } list_dir($stage));
        1;
    };
    my $err = $@;
    remove_tree($stage);
    if (!$ok) { unlink $out; stop("Export failed: $err") }
    say_("\nBundle:  ", shown($out));
    say_(sprintf 'Size:    %.1f MB', (-s $out) / 1e6);
    say_("\nKeep it private. It holds your full conversations", $opt{'with-code'} ? ' and your code' : '', ", including any passwords or keys in them.");
}

# ---------------------------------------------------------------- bundle reading
sub tar_in {
    my ($dir, @args) = @_;
    local $ENV{COPYFILE_DISABLE} = 1;    # no ._ files from macOS
    run_in($dir, 'tar', @args);
}
sub run_in {    # start a program inside a folder, so Windows drive letters never reach it
    my ($dir, @cmd) = @_;
    my $pid = fork // die "fork: $!\n";
    if (!$pid) { chdir $dir or POSIX::_exit(3); { no warnings; exec @cmd } POSIX::_exit(4) }
    waitpid $pid, 0;
    die "$cmd[0] failed (exit " . ($? >> 8) . ")\n" if $?;
}
sub tar_read {
    my ($dir, @args) = @_;
    my $pid = open(my $p, '-|') // die "fork: $!\n";
    if (!$pid) { chdir $dir or POSIX::_exit(3); { no warnings; exec 'tar', @args } POSIX::_exit(4) }
    local $/;
    my $d = <$p>;
    close $p or die "tar could not read the bundle\n";
    return $d;
}

sub read_manifest {
    my $b = shift;
    stop("Bundle not found: ", chars($b)) unless -f $b;
    my $m = eval { from_json(tar_read(dirname($b), '-xzOf', './' . basename($b), 'manifest.json')) };
    stop("This isn't a SessionFerry bundle: ", chars($b)) unless ref $m eq 'HASH' && $m->{format};
    stop("This bundle was made by a newer version. Update the plugin first.") if $m->{format} > $FORMAT;
    return check_manifest($m);
}
sub check_manifest {    # nothing in a list from elsewhere may name a place outside Claude's folders
    my $m = shift;
    for my $r (@{ $m->{records} }) {
        stop("The bundle has an unexpected session name") unless "$r->{account}/$r->{org}/$r->{file}" =~ m{\A$UUID/$UUID/local_$UUID\.json\z};
    }
    for my $c (@{ $m->{code} || [] }) {
        stop("The bundle has an unexpected code folder") if $c->{id} !~ /\A\d+\z/ || grep { m{^[/\\]|^[A-Za-z]:|(?:^|[/\\])\.\.(?:[/\\]|$)} } @{ $c->{crlf} || [] };
    }
    for my $p (@{ $m->{projects} }) { stop("The bundle has an unexpected folder name") unless $p->{dir} =~ /\A[A-Za-z0-9_.-]+\z/ && $p->{dir} !~ /\A\.+\z/ }
    return $m;
}

sub unpack_bundle {    # refuse anything that could write outside the unpack folder
    my ($b, $to) = @_;
    my @in = (dirname($b), './' . basename($b));
    for (split /\n/, tar_read($in[0], '-tzvf', $in[1])) { stop("The bundle contains links or special files, so it was not opened") unless /^[-d]/ }
    for (split /\n/, tar_read($in[0], '-tzf', $in[1])) {
        stop("The bundle contains an unsafe path, so it was not opened: $_")
            if m{^[/\\]|^[A-Za-z]:|(?:^|[/\\])\.\.(?:[/\\]|$)} || !m{^(?:manifest\.json|CLAUDE\.md|(?:projects|records|code)(?:/|$))};
    }
    remove_tree($to);
    make_path($to);
    rename_safe_extract($b, $to);
}
sub rename_safe_extract {
    my ($b, $to) = @_;
    my $tmp = "$to/bundle.tar.gz";
    link($b, $tmp) or copy($b, $tmp) or die "$b: $!\n";
    tar_in($to, '-xzf', 'bundle.tar.gz');
    unlink $tmp;
}

# ---------------------------------------------------------------- import: decide
sub choose_account {    # returns [account, org] to use instead of the original, or undef to keep it
    my ($m, $store) = @_;
    if ($opt{account}) { return [$1, $2] if $opt{account} =~ m{\A($UUID)/($UUID)\z}; stop("--account must look like ACCOUNT/ORGANIZATION") }
    my %src  = map { $_->{account} => 1 } @{ $m->{records} };
    my @here = accounts_in($store);
    my ($me, $org) = signed_in();
    my %known = map { $_ => 1 } (map { $_->[0] } @here), grep { defined } $me;
    return undef if !%known || !grep { !$known{$_} } keys %src;
    push @here, [$me, $org] if $me && $org && !grep { $_->[0] eq $me && $_->[1] eq $org } @here;
    stop("These sessions belong to a different Claude account than the one on this computer.\n",
        "Sign in to the Claude app with the original account, or choose one of these with --account:\n",
        map { "  $_->[0]/$_->[1]\n" } @here);
}

sub build_plan {
    my $m   = shift;
    my $win = $m->{os} eq 'windows';
    my ($app) = $opt{'no-app'} ? () : app_dirs();
    my @maps;
    for my $x (@{ $opt{map} }) {
        my ($o, $n) = ref $x ? @$x : map { chars($_) } split /=/, $x, 2;
        stop("--map needs OLD=NEW with two full folder paths, not: ", ref $x ? "@$x" : chars($x))
            unless defined $n && $o =~ m{^(?:[A-Za-z]:[\\/]?|/|\\\\).} && $n =~ m{^(?:[A-Za-z]:[\\/]?|/|\\\\).};
        push @maps, [$o, $n];
    }
    my %own = map { key($_->[0], $win) => 1 } @maps;
    my @auto = ([$m->{home}, $NATIVE_HOME]);
    unshift @auto, [$m->{app_dir}, chars($app)] if $m->{app_dir} && $app;
    push @maps, grep { !$own{ key($_->[0], $win) } } @auto;
    my $conv = mapper(\@maps, $win);

    my (@go, @skip, %to_dir);
    for my $p (@{ $m->{projects} }) {
        my ($new, $dir) = defined $p->{cwd} ? $conv->($p->{cwd}) : ();
        if (defined $new) { $dir = enc($new) }
        elsif (!defined $p->{cwd}) {    # no conversation says which folder this is: match on the encoded name
            for my $mm (sort { length $b->[0] <=> length $a->[0] } @maps) {
                my $e = enc(canon($mm->[0], $win));
                next unless $p->{dir} =~ /\A\Q$e\E(-.*)?\z/;
                $dir = enc($mm->[1]) . ($1 // '');
                last;
            }
        }
        if (!defined $dir) { push @skip, { %$p, why => 'no new folder given' }; next }
        if (length $dir > 200) { push @skip, { %$p, why => 'the new folder path is too long' }; next }
        # A history folder whose conversations moved into subfolders keeps its own name.
        push @go, { %$p, new => $new, to => $dir };
        $to_dir{ $p->{dir} } = $dir;
    }
    return { maps => \@maps, conv => $conv, app => $app, go => \@go, skip => \@skip, code => code_plan($m, $conv) };
}

sub show_plan {
    my ($m, $pl) = @_;
    my $twin = is_win_path($NATIVE_HOME);
    my @coming = map { $_->{new} } grep { !$_->{why} } @{ $pl->{code} };
    say_("From:  $m->{os}, $m->{home}  (exported $m->{created})");
    say_("To:    $OS, $NATIVE_HOME\n");
    say_("Projects:");
    for my $p (@{ $pl->{go} }) {
        say_("  ", $p->{cwd} // $p->{dir}, "\n    -> ", $p->{new} // $p->{to}, '  [', plural($p->{sessions}, 'conversation'), ']',
            defined $p->{new} && !-d phys(bytes($p->{new})) && !grep({ under($p->{new}, $_, $twin) } @coming) ? '  (folder not on this computer yet)' : '');
    }
    say_("  SKIPPED ", $_->{cwd} // $_->{dir}, ": $_->{why}") for @{ $pl->{skip} };
    if (@{ $pl->{code} }) {
        say_("\nCode:");
        say_($_->{why} ? "  NOT COPIED $_->{root}: $_->{why}" : sprintf '  %s  [%d files, %.1f MB]', $_->{new}, $_->{files}, $_->{bytes} / 1e6) for @{ $pl->{code} };
    }
    say_("\nApp sessions: ", scalar @{ $m->{records} });
    say_("  $_->{title}", $_->{archived} ? '  (archived)' : '') for @{ $m->{records} };
    say_("\nAlso: ", $opt{retention}
        ? "cleanupPeriodDays is raised to $KEEP_DAYS in Claude's settings, because Claude Code deletes\nconversations older than 30 days by default."
        : "Claude's cleanup setting is left alone, so conversations older than 30 days may be deleted.");
}

sub write_launcher {    # a file to double-click; it runs its own copy of this script, outside the Claude app
    my ($name, $args) = @_;
    my $go = launcher_path($name);
    if (!-e "$WORK/sessionferry.pl" || slurp($0) ne slurp("$WORK/sessionferry.pl")) {
        spew("$WORK/sessionferry.pl", slurp($0));
    }
    if ($OS eq 'windows') {
        chomp(my $git = `cygpath -w / 2>/dev/null` // '');
        $git =~ s{\\$}{};
        $args =~ s{HERE/(\S+)}{"%~dp0$1"}g;
        spew($go, join "\r\n", '@echo off', $git ? qq{set "PATH=$git\\usr\\bin;$git\\cmd;%PATH%"} : (), qq{perl "%~dp0sessionferry.pl" $args}, 'pause', '');
    } else {
        $args =~ s{HERE/}{./}g;
        spew($go, qq{#!/bin/bash\ncd "\$(dirname "\$0")" && perl ./sessionferry.pl $args\n});
        chmod 0755, $go;
    }
    return $go;
}

sub run_plan {
    my $b = phys($opt{bundle} // stop("Which bundle? Use --bundle FILE"));
    my $m = read_manifest($b);
    my $pl = build_plan($m);
    show_plan($m, $pl);
    if (@{ $m->{records} } && !$opt{'no-app'}) {
        stop("The Claude app has no data on this computer yet. Install it, sign in, open the Code tab once, then plan again.") unless $pl->{app};
        choose_account($m, "$pl->{app}/claude-code-sessions");
    }
    # The app must be closed while its records are added, so the last step runs outside it.
    make_path($WORK);
    my $abs = $b =~ m{^(?:/|[A-Za-z]:)} ? $b : do { require Cwd; Cwd::getcwd() . "/$b" };
    spew("$WORK/plan.json", pretty({ bundle => chars($abs), map => $pl->{maps}, account => $opt{account}, retention => $opt{retention} ? 1 : 0, code => $opt{code} ? 1 : 0,
        no_app => $opt{'no-app'} ? 1 : 0, claude_dir => $opt{'claude-dir'} && chars($CLAUDE), app_dir => $opt{'app-dir'} && chars(phys($opt{'app-dir'})) }));
    my $go = write_launcher('finish-import', 'finish --plan HERE/plan.json');
    say_("\nNothing has been imported yet. To finish:");
    say_("  1. Quit the Claude app completely.");
    say_($OS eq 'linux' ? "  2. Run:  bash \"" . chars($go) . '"' : "  2. Double-click:  " . shown($go));
    say_("  3. Open the Claude app and look in the Code tab.");
}

# ---------------------------------------------------------------- import: do it
sub protect_history {    # before any old conversation lands, or the next start could delete it
    my $f = "$CLAUDE/settings.json";
    my $s = {};
    if (-f $f && -s _) {
        $s = eval { from_json(slurp($f)) };
        stop("Couldn't read ", chars($f), ". Fix it, or add  \"cleanupPeriodDays\": $KEEP_DAYS  yourself and plan again with --no-retention.") unless ref $s eq 'HASH';
    }
    return if ($s->{cleanupPeriodDays} // 0) >= $KEEP_DAYS;
    $s->{cleanupPeriodDays} = $KEEP_DAYS;
    make_path($CLAUDE);
    spew(-l $f ? readlink_abs($f) : $f, pretty($s));
}
sub readlink_abs { my $f = shift; my $t = readlink $f; return $t =~ m{^/} ? $t : dirname($f) . "/$t" }

sub cwd_fixer {    # only the "cwd" fields change; everything said stays byte for byte
    my $conv = shift;
    my $js = JSON::PP->new->utf8->allow_nonref;
    my %memo;
    return sub {
        my $l = shift;
        $l =~ s{("cwd"\s*:\s*)("(?:[^"\\]++|\\.)*+")}{
            my ($k, $v) = ($1, $2);
            $memo{$v} //= do { my $n = eval { $conv->($js->decode($v)) }; defined $n ? $js->encode($n) : $v };
            $k . $memo{$v}
        }ge;
        return $l;
    };
}
sub convert_transcript {
    my ($from, $to, $conv) = @_;
    my $fix = cwd_fixer($conv);
    make_path(dirname($to));
    my @s = stat $from;
    my $tmp = "$to.sessionferry-tmp";
    open my $i, '<:raw', $from or die "$from: $!\n";
    open my $o, '>:raw', $tmp or die "$tmp: $!\n";
    while (my $l = <$i>) {
        print {$o} $fix->($l) or die "$tmp: $!\n";
    }
    close $i;
    close $o or die "$tmp: $!\n";
    utime $s[8], $s[9], $tmp if $opt{retention};    # keep the original date, so lists stay in order
    rename $tmp, $to or die "$to: $!\n";
}

sub is_text { my $f = B::svref_2object(\$_[0])->FLAGS; return ($f & B::SVp_POK()) && !($f & (B::SVp_IOK() | B::SVp_NOK())) }
sub convert_paths {
    my ($x, $conv) = @_;
    for my $v (ref $x eq 'HASH' ? values %$x : ref $x eq 'ARRAY' ? @$x : ()) {
        if (ref $v) { convert_paths($v, $conv) }
        elsif (defined $v && is_text($v) && $v =~ m{^(?:[A-Za-z]:[\\/]|/|\\\\)}) { my $n = $conv->($v); $v = $n if defined $n }
    }
}

sub localized_record {    # an app session from another computer, made fit for this one
    my ($d, $conv, $acct) = @_;
    delete $d->{promptAppendSnapshot};    # describes the old computer; the app writes a new one
    $d->{permissionMode} = 'default' if ($d->{permissionMode} // '') eq 'bypassPermissions';
    if ($acct) { delete $d->{bridgeSessionIds}; $d->{remoteMcpServersConfig} = [] if $d->{remoteMcpServersConfig} }
    convert_paths($d, $conv);
    return $d;
}

sub run_finish {
    my $f = phys($opt{plan} // stop("Which plan? Use --plan FILE"));
    my $saved = eval { from_json(slurp($f)) } or stop("Couldn't read the plan: ", chars($f));
    @opt{qw(map account retention code no-app)} = @$saved{qw(map account retention code no_app)};
    $opt{'app-dir'} ||= bytes($saved->{app_dir}) if $saved->{app_dir};
    $CLAUDE = bytes($saved->{claude_dir}) if $saved->{claude_dir};
    stop("The Claude app is still open. Quit it completely, then run this again.") if app_running();

    my $b = bytes($saved->{bundle});
    my $m = read_manifest($b);
    my $pl = build_plan($m);
    my ($conv, $store, $acct) = ($pl->{conv});
    if (@{ $m->{records} } && !$opt{'no-app'}) {
        stop("The Claude app has no data on this computer yet. Open it, sign in, open the Code tab once, quit it, then run this again.") unless $pl->{app};
        $store = "$pl->{app}/claude-code-sessions";
        $acct = choose_account($m, $store);
    }
    make_path($WORK);
    my $un = "$WORK/unpacked";
    say_("Unpacking...");
    unpack_bundle($b, $un);
    my $umask = umask 077;    # conversations are private
    protect_history() if $opt{retention};

    say_("Copying conversations...");
    my ($added, $kept) = (0, 0);
    for my $p (@{ $pl->{go} }) {
        $added += copy_tree("$un/projects/$p->{dir}", "$CLAUDE/projects/$p->{to}", sub {
            my ($from, $to) = @_;
            if (-e $to) { $kept++; return 0 }    # never replace what's already here
            $to =~ /\.jsonl$/ ? convert_transcript($from, $to, $conv) : copy_file($from, $to);
            return 1;
        });
    }
    if (-f "$un/CLAUDE.md" && !-e "$CLAUDE/CLAUDE.md") { copy_file("$un/CLAUDE.md", "$CLAUDE/CLAUDE.md"); $added++ }

    my ($new, $there, @problems) = (0, 0);
    if ($store) {
        say_("Adding app sessions...");
        for my $r (@{ $m->{records} }) {
            my $cwd = $conv->($r->{cwd} // '');
            if (!defined $cwd) { push @problems, "$r->{title}: skipped, no new folder given for " . ($r->{cwd} // 'it'); next }
            my $dir = "$store/" . ($acct ? "$acct->[0]/$acct->[1]" : "$r->{account}/$r->{org}");
            if (-e "$dir/$r->{file}") { $there++; next }
            my $d = eval { from_json(slurp("$un/records/$r->{account}/$r->{org}/$r->{file}")) };
            if (ref $d ne 'HASH') { push @problems, "$r->{title}: its record couldn't be read"; next }
            if (($d->{cliSessionId} // '') !~ /\A$UUID\z/ || !-f "$CLAUDE/projects/" . enc($cwd) . "/$d->{cliSessionId}.jsonl") {
                push @problems, "$r->{title}: skipped, its conversation isn't in the bundle"; next;
            }
            make_path($dir);
            spew("$dir/$r->{file}", to_json(localized_record($d, $conv, $acct)));
            $new++;
            say_("  + $r->{title}");
        }
    }
    umask $umask;
    my @placed;
    for my $c (@{ $pl->{code} }) {
        next if $c->{why};
        say_("Copying code to $c->{new}...");
        if (eval { place_code("$un/code/$c->{id}", $c); 1 }) { push @placed, $c }
        else { chomp(my $e = chars($@)); push @problems, "Code for $c->{new} wasn't copied: $e" }
    }
    remove_tree($un);
    say_("\nDone.");
    say_("  ", plural($added, 'conversation file'), " added", $kept ? ", $kept already here and left alone" : '');
    say_("  ", plural($new, 'app session'), " added", $there ? ", $there already here and left alone" : '') if $store;
    say_("  Code: $_->{new}  [", plural($_->{files}, 'file'), ']') for @placed;
    say_("  ! Code not copied, $_->{why}. It's still in the bundle.") for grep { $_->{why} } @{ $pl->{code} };
    say_("  SKIPPED $_->{cwd}: $_->{why}") for grep { defined $_->{cwd} } @{ $pl->{skip} };
    say_("  ! $_") for @problems;
    for my $p (grep { defined $_->{new} && !-d phys(bytes($_->{new})) } @{ $pl->{go} }) { say_("  ! Put your code at $p->{new} before you continue those sessions") }
    say_("\nOpen the Claude app and look in the Code tab, or run  claude --resume  in the project folder.");
    say_("Once everything looks right, delete the bundle: ", shown($b));
}

my ($CONF, $STATE, $KEYFILE) = map { "$WORK/$_" } qw(sync.json sync-state.json sync.key);
my $ROUNDS = 600_000;
my (%key, $VAULT, $TMP);

# ---------------------------------------------------------------- sync: through a private git repository
# The same files as in a shared folder (below), one branch per computer. Each branch is a single
# commit that is replaced every time, so the repository doesn't grow with every sync.
my ($GIT, $SHARED) = ("$WORK/sync-git", "$WORK/sync-data");
my ($REPO, $GH, %REMOTE);

sub git_data {    # runs inside our own bare repository; dies with git's own explanation
    my ($in, @a) = @_;
    spew("$GIT/stdin.tmp", $in // '');
    my @who = $GH ? ('-c', 'credential.helper=', '-c', "credential.helper=!'$GH' auth git-credential") : ();
    local %ENV = (%ENV, GIT_DIR => '.', GIT_TERMINAL_PROMPT => 0, GIT_SSH_COMMAND => $ENV{GIT_SSH_COMMAND} // 'ssh -oBatchMode=yes',
        (map { ("GIT_${_}_NAME" => 'SessionFerry', "GIT_${_}_EMAIL" => 'sessionferry@localhost', "GIT_${_}_DATE" => '2000-01-01T00:00:00Z') } qw(AUTHOR COMMITTER)));
    delete @ENV{qw(GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_NAMESPACE)};
    my $pid = open(my $p, '-|') // die "fork: $!\n";
    if (!$pid) {
        chdir $GIT or POSIX::_exit(3);
        open STDIN, '<', 'stdin.tmp' or POSIX::_exit(3);
        open STDERR, '>', 'stderr.tmp' or POSIX::_exit(3);
        { no warnings; exec 'git', '-c', 'gc.autoDetach=false', '-c', 'gc.pruneExpire=now', @who, @a }
        POSIX::_exit(4);
    }
    binmode $p;
    local $/;
    my $out = <$p> // '';
    return $out if close $p;
    my @why = grep { /\S/ } split /\n/, eval { chars(slurp("$GIT/stderr.tmp")) } // '';
    die((grep({ /^(?:fatal|error|remote: error| ! )/ } @why))[0] // $why[-1] // 'git failed', "\n");
}

sub is_public {    # can somebody without a sign-in read it?
    my $url = shift;
    $url =~ s{^(?:ssh://)?\w[\w.-]*@([\w.-]+)(?::\d+/|[:/])}{https://$1/};    # what an SSH address looks like to a visitor
    return 0 unless $url =~ m{^https://};
    my $empty = "$WORK/sync-nobody";
    make_path($empty);
    local %ENV = (%ENV, HOME => $empty, USERPROFILE => $empty, GIT_CONFIG_GLOBAL => '/dev/null', GIT_TERMINAL_PROMPT => 0, GCM_INTERACTIVE => 'never', GIT_ASKPASS => '');
    delete @ENV{qw(SSH_ASKPASS GIT_DIR GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS)};
    my $pid = fork // die "fork: $!\n";
    if (!$pid) { open STDOUT, '>', '/dev/null'; open STDERR, '>', '/dev/null'; chdir $empty; { no warnings; exec 'git', '-c', 'credential.helper=', 'ls-remote', $url } POSIX::_exit(4) }
    waitpid $pid, 0;
    my $yes = $? == 0;
    remove_tree($empty);
    return $yes;
}

sub cant_reach { my $why = shift; chomp $why; stop("Couldn't reach $REPO\n  $why\nCheck your internet connection, and that this computer is signed in to GitHub (gh auth login).") }

sub repo_fetch {
    if (!-f "$GIT/HEAD") { make_path($GIT); eval { git_data(undef, 'init', '-q', '--bare', '.'); 1 } or stop("git: $@") }
    stop("$REPO can be read by anyone. Make it private on GitHub first. Nothing was sent.") if is_public($REPO);
    eval { git_data(undef, 'fetch', '-q', '--prune', '--no-tags', $REPO, '+refs/heads/*:refs/remotes/origin/*'); 1 } or cant_reach($@);
    %REMOTE = ();
    for my $id (map { m{^refs/remotes/origin/device-([0-9a-f]{16})$} ? $1 : () } split /\n/, git_data(undef, 'for-each-ref', '--format=%(refname)', 'refs/remotes/origin/')) {
        for (split /\n/, git_data(undef, 'ls-tree', '-r', "refs/remotes/origin/device-$id")) { $REMOTE{$id}{$2} = $1 if m{^100644 blob ([0-9a-f]{40,64})\t(index|b/[0-9a-f]{64})$} }
    }
    make_path($SHARED);
    my $v = eval { git_data(undef, 'cat-file', 'blob', 'refs/remotes/origin/sessionferry:vault.json') };
    spew("$SHARED/vault.json", $v) if defined $v;
    return defined $v;
}

sub repo_commit {    # name => file, all relative to $SHARED; returns (commit, tree)
    my %f = @_;
    my @n = sort keys %f;
    my @h = split /\n/, git_data(join('', map { "../sync-data/$f{$_}\n" } @n), 'hash-object', '-w', '--no-filters', '--stdin-paths');
    die "git stored fewer files than expected\n" unless @h == @n;
    my (@top, @b);
    for my $i (0 .. $#n) { if ($n[$i] =~ m{^b/(.+)}) { push @b, "100644 blob $h[$i]\t$1\n" } else { push @top, "100644 blob $h[$i]\t$n[$i]\n" } }
    if (@b) { chomp(my $t = git_data(join('', @b), 'mktree')); push @top, "040000 tree $t\tb\n" }
    chomp(my $tree = git_data(join('', @top), 'mktree'));
    chomp(my $commit = git_data("SessionFerry data\n", 'commit-tree', $tree));
    return ($commit, $tree);
}

sub repo_publish_key {    # never replaces what another computer put there
    my ($commit) = repo_commit('vault.json' => 'vault.json', 'README.md' => 'README.txt');
    return if eval { git_data(undef, 'push', '-q', $REPO, "$commit:refs/heads/sessionferry"); 1 };
    my $why = $@;
    unlink $KEYFILE, "$SHARED/vault.json";
    stop("Another computer set this up at the same moment. Run this again and type the same passphrase.") if $why =~ /rejected|fetch first|non-fast-forward|cannot lock ref/;
    cant_reach($why);
}

sub repo_push {
    my $id = shift;
    my $me = "devices/$id";
    my ($commit, $tree) = repo_commit(index => "$me/index", map { ("b/$_" => "$me/b/$_") } list_dir("$SHARED/$me/b"));
    my $there = eval { git_data(undef, 'rev-parse', '-q', '--verify', "refs/remotes/origin/device-$id^{tree}") } // '';
    return if $there eq "$tree\n";
    say_("Uploading...");
    eval { git_data(undef, 'push', '-q', '--force', $REPO, "$commit:refs/heads/device-$id"); 1 } or cant_reach($@);
    git_data(undef, 'update-ref', "refs/remotes/origin/device-$id", $commit);
    eval { git_data(undef, 'gc', '--auto', '--quiet') };
}

sub github_repo {    # the user's own private repository for this, made on first use
    my ($gh) = map { chomp; $_ } `command -v gh 2>/dev/null`;
    stop("GitHub's tool (gh) isn't installed. Either install it from https://cli.github.com and run  gh auth login,\nor make an empty PRIVATE repository at https://github.com/new and use --repo with its address.") unless $gh;
    chomp(my $me = `gh api user --jq .login 2>/dev/null` // '');
    stop("This computer isn't signed in to GitHub. Run  gh auth login  in a terminal, then try again.") unless $me =~ /\A[A-Za-z0-9_-]+\z/;
    my $name = "$me/sessionferry-data";
    chomp(my $seen = `gh repo view $name --json visibility --jq .visibility 2>/dev/null` // '');
    if ($seen eq '') {
        system('gh', 'repo', 'create', $name, '--private', '--description', 'My Claude Code sessions, encrypted by SessionFerry') == 0 or stop("Couldn't create $name on GitHub.");
    }
    elsif ($seen ne 'PRIVATE') { stop("https://github.com/$name isn't private. Make it private on GitHub first.") }
    return ("https://github.com/$name.git", $gh);
}

# Everything that reads another computer's files goes through these two.
sub device_ids { return $REPO ? sort keys %REMOTE : grep { -f "$VAULT/devices/$_/index" } list_dir("$VAULT/devices") }
sub read_shared {
    my $f = shift;
    return slurp($f) unless $REPO;
    my ($id, $n) = $f =~ m{/devices/([0-9a-f]{16})/(.+)\z} or die "unexpected name\n";
    return git_data(undef, 'cat-file', 'blob', $REMOTE{$id}{$n} // die "not there yet\n");
}

# ---------------------------------------------------------------- sync: the shared folder
# FOLDER/sessionferry-sync/vault.json            how the key is made from the passphrase (nothing secret)
# FOLDER/sessionferry-sync/devices/<id>/index    one computer's list of sessions, encrypted
# FOLDER/sessionferry-sync/devices/<id>/b/<name> its files, encrypted
# Every computer writes only below its own id, so a cloud drive never sees two writers of one file.
END { my $rc = $?; remove_tree($TMP) if $TMP; $? = $rc }

sub random_hex { my $n = shift; open my $f, '<:raw', '/dev/urandom' or die "/dev/urandom: $!\n"; read($f, my $b, $n) == $n or die "/dev/urandom: short read\n"; return unpack 'H*', $b }

sub stretch {    # PBKDF2-HMAC-SHA256, first block
    my ($pass, $salt, $rounds) = @_;
    my $out = my $u = hmac_sha256($salt . pack('N', 1), $pass);
    $out ^= ($u = hmac_sha256($u, $pass)) for 2 .. $rounds;
    return $out;
}

sub use_master {
    my $m = shift;
    %key = map { $_ => hmac_sha256("sessionferry $_", $m) } qw(enc mac name check);
}

sub same_bytes { my ($x, $y) = @_; return length $x == length $y && ($x ^ $y) !~ /[^\0]/ }

sub ask_hidden {
    my $q = shift;
    local $SIG{INT} = sub { system('stty', 'echo'); print "\n"; exit 1 };
    print $q;
    system('stty', '-echo');
    my $l = <STDIN>;
    system('stty', 'echo');
    print "\n";
    $l //= '';
    $l =~ s/[\r\n]+\z//;
    return $l;
}

sub open_vault {    # the passphrase is only ever typed into a terminal, never into a Claude chat
    my $c = shift;
    my $where = $c->{repo} // $c->{folder};
    my $wait = $REPO ? '' : ' Wait for the cloud drive to finish, then try again.';
    if ($REPO) {
        $VAULT = $SHARED;
        if (!repo_fetch() && -f "$VAULT/vault.json") { if (-f $KEYFILE) { repo_publish_key() } else { unlink "$VAULT/vault.json" } }
    }
    else {
        $VAULT = phys(bytes($c->{folder})) . '/sessionferry-sync';
        stop("The shared folder isn't there: $c->{folder}\nIs the cloud drive running and signed in?") unless -d dirname($VAULT);
    }
    my $v = -f "$VAULT/vault.json" ? eval { from_json(slurp("$VAULT/vault.json")) } : undef;
    stop("$where has a damaged vault.json.$wait")
        if -f "$VAULT/vault.json" && !(ref $v eq 'HASH' && ($v->{salt} // '') =~ /\A[0-9a-f]{32}\z/ && ($v->{check} // '') =~ /\A[0-9a-f]{64}\z/ && ($v->{rounds} // '') =~ /\A\d{1,8}\z/);
    stop("This sync folder was made by a newer version. Update the plugin first.") if $v && $v->{format} > $FORMAT;
    if (my $k = -f $KEYFILE ? eval { from_json(slurp($KEYFILE)) } : undef) {
        stop("The sync data that was in $where is gone.$wait\nTo start over, delete ", shown($KEYFILE), " first.") unless $v;
        use_master(pack 'H*', $k->{master});
        return if same_bytes(pack('H*', $v->{check}), $key{check});
        stop("The sync folder was set up again with another passphrase. Delete ", shown($KEYFILE), " and run this again to type the new one.");
    }
    my $given = $ENV{SESSIONFERRY_PASSPHRASE};    # for the tests
    if ($opt{'passphrase-stdin'}) { $given = <STDIN>; $given =~ s/[\r\n]+\z// if defined $given; stop("This needs your passphrase once.") unless length($given // '') }    # from the window
    stop("This needs your passphrase once. Double-click  ", shown(launcher_path('sync-sessions')), "  and type it there.") unless defined $given || -t STDIN;
    if ($v) {
        stop("The sync folder has unexpected settings, so it was not used.") if $v->{rounds} < $ROUNDS;
        say_("Type the passphrase you chose on your other computer. Nothing appears while you type.");
        for my $try (1 .. 3) {
            use_master(my $m = stretch($given // ask_hidden('Passphrase: '), pack('H*', $v->{salt}), $v->{rounds}));
            if (same_bytes(pack('H*', $v->{check}), $key{check})) { spew($KEYFILE, to_json({ master => unpack 'H*', $m })); return }
            last if defined $given;
            say_("That isn't the passphrase used on the other computer.");
        }
        stop("Wrong passphrase. Nothing was synced.");
    }
    say_("This is the first computer to sync here.");
    say_("If you already set up another one, close this window and wait until the cloud drive has finished.") unless $REPO;
    say_('');
    say_("Choose a passphrase of at least 12 characters. You'll type it once on each computer.");
    say_("It can't be recovered, so keep it in your password manager. Nothing appears while you type.");
    my $p;
    while (1) {
        $p = $given // ask_hidden('Passphrase: ');
        if (length $p < 12) { stop("The passphrase needs at least 12 characters.") if defined $given; say_("Use at least 12 characters."); next }
        last if defined $given || ask_hidden('Again:      ') eq $p;
        say_("Those were different. Try again.");
    }
    my $salt = random_hex(16);
    use_master(my $m = stretch($p, pack('H*', $salt), $ROUNDS));
    make_path("$VAULT/devices");
    spew("$VAULT/README.txt", "Encrypted Claude Code sessions, synced by SessionFerry. Don't edit or move these files.\n");
    spew("$VAULT/vault.json", pretty({ format => $FORMAT, salt => $salt, rounds => $ROUNDS, check => unpack 'H*', $key{check} }));
    spew($KEYFILE, to_json({ master => unpack 'H*', $m }));
    repo_publish_key() if $REPO;
}

sub openssl {    # AES-256; the key goes through a file, because other programs can see a command line
    my ($data, @how) = @_;
    if (!$TMP) { $TMP = "$WORK/sync-tmp"; remove_tree($TMP); make_path($TMP); spew("$TMP/k", unpack('H*', $key{enc}) . "\n") }
    spew("$TMP/in", $data);
    unlink "$TMP/out";
    run_in($TMP, 'openssl', 'enc', @how, '-aes-256-cbc', '-pbkdf2', '-iter', '1000', '-md', 'sha256', '-pass', 'file:k', '-in', 'in', '-out', 'out');
    my $r = slurp("$TMP/out");
    unlink "$TMP/in", "$TMP/out";
    return $r;
}

sub seal {
    my ($name, $data) = @_;
    gzip(\$data => \my $z) or die "gzip failed\n";
    my $c = openssl($z, '-e', '-salt');
    return $c . hmac_sha256("$name\0$c", $key{mac});
}
sub unseal {    # undef unless this is exactly what one of your computers wrote under this name
    my ($name, $file) = @_;
    my $d = ref $file ? $$file : eval { read_shared($file) } // return undef;
    return undef if length $d < 48;
    my $mac = substr $d, -32, 32, '';
    return undef unless same_bytes($mac, hmac_sha256("$name\0$d", $key{mac}));
    my $z = openssl($d, '-d');
    gunzip(\$z => \my $out) or return undef;
    return $out;
}

# ---------------------------------------------------------------- sync: comparing
sub name_uuid { my $h = sha256_hex(join "\0", @_); return join '-', substr($h, 0, 8), substr($h, 8, 4), '4' . substr($h, 13, 3), 'a' . substr($h, 17, 3), substr($h, 20, 12) }

# Each message has its own id and conversations only grow at the end, so ids show which copy is ahead.
# Lines without an id are the app's own notes (title, mode, costs); they don't count as a difference.
sub lines {    # by searching, not matching: single lines can be many megabytes long
    my ($at, @l) = (0);
    while ((my $i = index $_[0], "\n", $at) >= 0) { push @l, substr $_[0], $at, $i + 1 - $at; $at = $i + 1 }
    push @l, substr $_[0], $at if $at < length $_[0];
    return @l;
}
sub message_ids {
    my @r;
    my $n = 0;
    for my $l (lines($_[0])) { $n++; my @u = $l =~ /"uuid"\s*:\s*"($UUID)"/g; push @r, [join(',', @u), $n] if @u }
    return \@r;
}
sub starts_with { my ($long, $short) = @_; return 0 if @$short > @$long; $long->[$_][0] eq $short->[$_][0] or return 0 for 0 .. $#$short; return 1 }

sub safe_rel { my $p = shift; return $p !~ m{[\\:\0-\x1f]|//|^/|/$} && !grep({ /\A\.{1,2}\z/ } split m{/}, $p) && $p =~ m{\A[A-Za-z0-9_.-]+/.} }

sub local_files {    # every file in Claude's history folders: "folder/rest" => path; and conversations by id
    my (%f, %id);
    for my $d (list_dir("$CLAUDE/projects")) {
        next if -l "$CLAUDE/projects/$d" || !-d "$CLAUDE/projects/$d";
        File::Find::find({ no_chdir => 1, follow => 0, wanted => sub {
            my $p = $File::Find::name;
            return if -l $p || !-f _ || basename($p) =~ /^\._|^\.DS_Store$|\.sessionferry-tmp$/;
            my $k = chars(substr $p, length("$CLAUDE/projects/"));
            $f{$k} = $p;
            $id{$1} //= $p if $k =~ m{\A[^/]+/($UUID)\.jsonl\z};
        } }, "$CLAUDE/projects/$d");
    }
    return (\%f, \%id);
}

sub local_records {    # app session file name => its copies (one per account that lists it)
    my $app = shift;
    my %r;
    return \%r if !$app || $opt{'no-app'};
    for my $ao (accounts_in("$app/claude-code-sessions")) {
        my $d = "$app/claude-code-sessions/$ao->[0]/$ao->[1]";
        for my $f (grep { /^local_$UUID\.json$/ } list_dir($d)) {
            my $doc = eval { from_json(slurp("$d/$f")) };
            push @{ $r{$f} }, { path => "$d/$f", doc => $doc } if ref $doc eq 'HASH' && $doc->{cliSessionId};
        }
    }
    return \%r;
}

# Title and archived state: the latest change wins. "When" is the sync that first noticed it.
my @CHOICES = qw(title isArchived);
sub plain { my $v = shift; return !defined $v ? '' : ref $v ? ($v ? 1 : 0) : $v }
sub notice_choices {
    my ($st, $recs) = @_;
    for my $f (keys %$recs) {
        for my $k (@CHOICES) {
            my $v = plain($recs->{$f}[0]{doc}{$k});
            my $was = $st->{choice}{$f}{$k};
            $st->{choice}{$f}{$k} = { v => $v, t => $was ? time : 0 } if !$was || $was->{v} ne $v;
        }
    }
}
# Where a session stands; taken from the other computer when its conversation is ahead.
my @PROGRESS = qw(cliSessionId priorCliSessionIds priorCliSessionLeftAt lastActivityAt lastAssistantCliSessionId lastAssistantUuid
    lastTurnEdgeAt latestUserFrameAt completedTurns postTurnSummary postTurnSummaryFor turnWrapUp lastTurnReport lastTurnCutShort
    rewindEdges turnOpenAt turnOpenFor interruptedAwaitingPerson interruptedByQuitAt model effort);

sub remember_version {    # the versions a notes file has had, oldest first
    my ($st, $k, @h) = @_;
    my $w = $st->{versions}{$k} ||= [];
    for my $h (@h) { @$w = ((grep { $_ ne $h } @$w), $h) }
    splice @$w, 0, @$w - 50 if @$w > 50;
}

# ---------------------------------------------------------------- sync: send
sub device_dir { return "$VAULT/devices/$_[0]" }

# Has a file stayed as it was when it was last read? Dates are in whole seconds, so a file that had only just
# been changed when it was read could have changed again within that second: such a file is always read again.
sub same_file { my ($was, $s) = @_; return $was && $was->{s} == $s->[7] && $was->{m} == $s->[9] && $was->{m} < ($was->{t} // 0) - 3 }

sub sync_send {
    my ($c, $st) = @_;
    step('Looking for what changed...');
    my $inv = inventory();
    my $me = device_dir($c->{id});
    make_path("$me/b");
    my (@files, %used, @problems);
    my ($sent, $bytes) = (0, 0);
    my ($all) = local_files();
    my $recs = local_records($inv->{app});
    notice_choices($st, $recs);
    my %cache;
    my %mine = map { $_->{dir} => 1 } @{ $inv->{projects} };
    for my $k (sort keys %$all) {
        my ($dir) = $k =~ m{\A([^/]+)/} or next;
        next unless $mine{$dir} && safe_rel($k);
        my $p = $all->{$k};
        my $now = time;
        my @s = stat $p or next;
        my $was = $st->{sent}{$k};
        my ($b, $h);
        if (same_file($was, \@s) && -f "$me/b/$was->{b}") { ($b, $h) = @$was{qw(b h)}; $now = $was->{t} }
        else {
            my $d = eval { slurp($p) };
            if (!defined $d) { push @problems, shown($p) . " couldn't be read"; next }
            substr($d, rindex($d, "\n") + 1) = '' if $k =~ /\.jsonl$/;    # a line that is still being written
            $h = sha256_hex($d);
            $b = hmac_sha256_hex($h, $key{name});
            if (!-f "$me/b/$b") {
                my $x = seal("file $b", $d);
                if ($REPO && length $x > 95e6) { push @problems, shown($p) . " is too big for GitHub (100 MB), so it wasn't sent"; next }
                spew("$me/b/$b", $x);
                $sent++;
                $bytes += length $x;
            }
        }
        $cache{$k} = { s => $s[7], m => $s[9], t => $now, b => $b, h => $h };
        $used{$b} = 1;
        my %e = (p => $k, b => $b, h => $h, t => $s[9]);
        if ($k =~ /\.jsonl$/) { $e{root} = $st->{root}{$1} if $k =~ m{\A[^/]+/($UUID)\.jsonl\z} && $st->{root}{$1} }
        else { remember_version($st, $k, $h); $e{was} = $st->{versions}{$k} }
        push @files, \%e;
        $st->{known}{$k} = 1;
        $st->{known}{$1} = 1 if $k =~ m{\A[^/]+/($UUID)\.jsonl\z};
    }
    my @records;
    for my $r (@{ $inv->{records} }) {
        my $doc = eval { from_json(slurp($r->{path})) } or next;
        delete @$doc{qw(promptAppendSnapshot bridgeSessionIds)};    # these belong to this computer
        push @records, { (map { $_ => $r->{$_} } qw(account org file title cwd cli archived)), doc => $doc, choice => $st->{choice}{ $r->{file} } };
        $st->{known}{ $r->{file} } = 1;
    }
    step('Packing your code...');
    my ($code, $cn, $cb, @cp) = $c->{code} // 1 ? code_send($st, $inv, $me, \%used) : ();
    push @problems, @cp;
    my $ix = { format => $FORMAT, tool => $VERSION, os => $OS, home => $NATIVE_HOME, app_dir => $inv->{app} ? chars($inv->{app}) : undef, name => $c->{name}, sources => $code,
        maps => $c->{map}, files => \@files, records => \@records, projects => [map { { dir => $_->{dir}, cwd => $_->{cwd}, sessions => $_->{sessions} } } @{ $inv->{projects} }] };
    my $sum = sha256_hex(to_json($ix));
    if (($st->{index} // '') ne $sum || !-f "$me/index") {
        $ix->{created} = strftime('%Y-%m-%dT%H:%M:%SZ', gmtime);
        spew("$me/index", seal("index $c->{id}", to_json($ix)));    # after the files it lists
        $st->{index} = $sum;
    }
    $st->{sent} = \%cache;
    unlink "$me/b/$_" for grep { /\A[0-9a-f]{64}\z/ && !$used{$_} } list_dir("$me/b");
    repo_push($c->{id}) if $REPO;
    say_("Sent:      ", $sent ? plural($sent, 'changed file') . sprintf(' (%.1f MB)', $bytes / 1e6) : 'nothing new');
    say_("Sent code: ", $cn ? plural($cn, 'changed file') . sprintf(' (%.1f MB)', $cb / 1e6) : 'nothing new') if $code;
    say_("  ! $_") for @problems;
}

sub others {    # the lists of all other computers
    my $c = shift;
    my @r;
    for my $id (grep { /\A[0-9a-f]{16}\z/ && $_ ne $c->{id} } device_ids()) {
        my $d = unseal("index $id", device_dir($id) . '/index');
        my $ix = defined $d ? eval { from_json($d) } : undef;
        if (ref $ix ne 'HASH') { say_("  ! One computer's list is damaged or still arriving. Sync again in a minute."); next }
        if ($ix->{format} > $FORMAT) { say_("  ! $ix->{name} uses a newer version. Update the plugin here."); next }
        check_manifest($ix);
        $ix->{id} = $id;
        push @r, $ix;
    }
    return @r;
}

# ---------------------------------------------------------------- sync: receive
sub put_text {    # replace a file only if nothing else changed it since it was read
    my ($p, $data, $time, $seen) = @_;
    if ($seen) { my @s = stat $p; die shown($p) . " is in use. Close Claude and sync again.\n" unless @s && $s[7] == $seen->[7] && $s[9] == $seen->[9] }
    make_path(dirname($p));
    spew($p, $data);
    utime $time, $time, $p if $time;
}

sub left_out { my $p = shift; return scalar grep { under($p, $_, $OS eq 'windows') } @{ $opt{leave} || [] } }
sub everything_here { local @opt{qw(project leave)} = ([], []); return inventory() }

sub places {    # where another computer's folders are on this one
    my ($c, $inv, $ix) = @_;
    my ($win, $remote_win) = ($OS eq 'windows', $ix->{os} eq 'windows');
    # The other computer's own choices also work in reverse, for folders this computer really has.
    my @have = ((grep { defined } map { $_->{cwd} } @{ $inv->{projects} }), @{ $opt{extra} || [] });
    my @back = grep { my $o = $_->[1]; grep { under($_, $o, $win) } @have } map { [$_->[1], $_->[0]] } @{ $ix->{maps} || [] };
    my %own = map { key($_->[0], $remote_win) => 1 } @{ $c->{map} };
    local $opt{map} = [@{ $c->{map} }, grep { !$own{ key($_->[0], $remote_win) } } @back];
    return build_plan($ix);
}

sub top_folders {    # another computer's folders, without those inside another
    my $ix = shift;
    my $win = $ix->{os} eq 'windows';
    my @r;
    for my $p (sort { length $a <=> length $b || $a cmp $b } grep { defined && $_ ne '@claude' } (map { $_->{root} } @{ ref $ix->{sources} ? $ix->{sources}{units} : [] }), map { $_->{cwd} } @{ $ix->{projects} }) {
        push @r, $p unless under($ix->{home}, $p, $win) || grep { under($p, $_, $win) } @r;
    }
    return @r;
}

sub keep_syncing {    # a folder that arrived without a conversation is synced back from here too
    my ($ix, $conv) = @_;
    my ($in) = code_roots(everything_here());
    my @new = grep { my $p = $_; defined $p && -d phys(bytes($p)) && !grep { under($p, $_, $OS eq 'windows') } @$in } map { $conv->($_) } top_folders($ix);
    return if !@new;
    push @{ $opt{extra} }, @new;
    my $c = from_json(slurp($CONF));
    $c->{extra} = $opt{extra};
    spew($CONF, pretty($c));
}

sub sync_receive {
    my ($c, $st, @from) = @_;
    step('Bringing in your chats and code...');
    my ($files, $ids) = local_files();
    my $inv = everything_here();
    my $app = $opt{'no-app'} ? undef : $inv->{app};
    my $recs = local_records($app);
    notice_choices($st, $recs);
    my $win = $OS eq 'windows';
    my %n;
    my (@both, @problems, %nowhere, %cn, @kept);
    my $code = $c->{code} // 1;
    if ($code) { notice_code($st, $_) for code_units($inv) }

    for my $ix (@from) {
        my $dev = $ix->{id};
        my $pl = places($c, $inv, $ix);
        my $all = $pl->{conv};
        my $conv = sub { my $p = $all->(shift); return defined $p && left_out($p) ? undef : $p };
        @{ $pl->{go} } = grep { !defined $_->{new} || !left_out($_->{new}) } @{ $pl->{go} };
        my $acct = $app && choose_account($ix, "$app/claude-code-sessions");    # stops before anything is written
        my %to = map { $_->{dir} => $_->{to} } @{ $pl->{go} };
        $nowhere{ $_->{cwd} // $_->{dir} } = $ix->{name} for @{ $pl->{skip} };
        my $seen = $st->{seen}{$dev} ||= {};
        my $as   = $st->{as}{$dev}   ||= {};    # their conversation id => ours
        my %ahead;
        my $fetch = sub {
            my $e = shift;
            die "unexpected name in $ix->{name}'s list\n" unless safe_rel($e->{p}) && $e->{b} =~ /\A[0-9a-f]{64}\z/;
            return unseal("file $e->{b}", device_dir($dev) . "/b/$e->{b}") // die "$ix->{name}: a file is still arriving. Sync again in a minute.\n";
        };
        my $localize = sub {    # their lines, with this computer's folders
            my ($text, $theirs, $ours) = @_;
            my $fix = cwd_fixer($conv);
            $text = $fix->($text);
            $text =~ s/("sessionId"\s*:\s*)"\Q$theirs\E"/$1"$ours"/g if $theirs ne $ours;
            return $text;
        };
        my $extend = sub {    # add what they have after our last common message
            my ($p, $mine, $their_text, $theirs, $ours, $e) = @_;
            my @seen = stat $p;
            my ($m, $t) = (message_ids($mine), message_ids($their_text));
            my $from = @$m ? $t->[$#$m][1] : 0;
            my @l = lines($their_text);
            $mine .= "\n" if length $mine && substr($mine, -1) ne "\n";
            put_text($p, $mine . $localize->(join('', @l[$from .. $#l]), $theirs, $ours), $e->{t}, \@seen);
        };

        # Conversations first; what belongs to them follows.
        my @talks = grep { $_->{p} =~ m{\A[^/]+/$UUID\.jsonl\z} } @{ $ix->{files} };
        for my $e (@talks) {
            my ($dir, $r) = $e->{p} =~ m{\A([^/]+)/($UUID)\.jsonl\z};
            next if !defined $to{$dir} || ($seen->{ $e->{p} } // '') eq $e->{b};
            eval {
                my $root = ($e->{root} // '') =~ /\A$UUID\z/ ? $e->{root} : $st->{root}{$r} // $r;
                my @family = grep { $ids->{$_} } $r, grep { $_ ne $r } $root, grep { $st->{root}{$_} eq $root } sort keys %{ $st->{root} || {} };
                my $gone = $st->{known}{$r} && !$ids->{$r} && !$as->{$r};
                if (!($gone && !@family)) {
                    my $text = $fetch->($e);
                    my $t = message_ids($text);
                    my %text = map { $_ => slurp($ids->{$_}) } @family;
                    my %mine = map { $_ => message_ids($text{$_}) } @family;
                    my ($has)    = grep { starts_with($mine{$_}, $t) } @family;
                    my ($behind) = grep { starts_with($t, $mine{$_}) } @family;
                    if (defined $has) { $as->{$r} = $has }
                    elsif (defined $behind) {
                        $extend->($ids->{$behind}, $text{$behind}, $text, $r, $behind, $e);
                        $as->{$r} = $behind; $ahead{$behind} = 1; $n{continued}++;
                    }
                    elsif (!$gone) {
                        my $id = $ids->{$r} ? name_uuid($root, map { $_->[0] } @$t) : $r;
                        my $p = "$CLAUDE/projects/$to{$dir}/$id.jsonl";
                        die "$id is already there\n" if -e $p;
                        put_text($p, $localize->($text, $r, $id), $e->{t});
                        $ids->{$id} = $files->{"$to{$dir}/$id.jsonl"} = $p;
                        $as->{$r} = $id;
                        if (@family) { $st->{root}{$id} = $root; $n{both}++ } else { $st->{root}{$id} = $root if $root ne $id; $n{new}++ }
                    }
                }
                $seen->{ $e->{p} } = $e->{b};
                1;
            } or do { chomp(my $x = chars($@)); push @problems, $x };
        }
        for my $e (@{ $ix->{files} }) {
            my ($dir, $rest) = $e->{p} =~ m{\A([^/]+)/(.+)\z} or next;
            next if $rest =~ /\A$UUID\.jsonl\z/ || !defined $to{$dir} || ($seen->{ $e->{p} } // '') eq $e->{b};
            eval {
                my ($k, $r, $id) = ("$to{$dir}/$rest");
                if ($rest =~ m{\A($UUID)/(.+)\z}) {    # subagents and saved results of one conversation
                    ($r, $id) = ($1, $as->{$1} // $1);
                    my $home = $ids->{$id} or return 1;    # that conversation isn't here, or was deleted here
                    $k = chars(substr dirname($home), length "$CLAUDE/projects/") . "/$id/$2";
                }
                my $p = "$CLAUDE/projects/" . bytes($k);
                if (!-e $p) {
                    if (!$st->{known}{$k}) {
                        my $d = $fetch->($e);
                        $d = $localize->($d, $r // '-', $id // '-') if $k =~ /\.jsonl$/;
                        put_text($p, $d, $e->{t});
                        $files->{$k} = $p;
                        remember_version($st, $k, grep { /\A[0-9a-f]{64}\z/ } @{ $e->{was} || [] }) if $k !~ /\.jsonl$/;
                        $n{notes}++ if !defined $r;
                    }
                }
                elsif ($k =~ /\.jsonl$/) {
                    my ($mine, $d) = (slurp($p), $fetch->($e));
                    my ($m, $t) = (message_ids($mine), message_ids($d));
                    $extend->($p, $mine, $d, $r // '-', $id // '-', $e) if @$t > @$m && starts_with($t, $m);
                }
                else {
                    my @s = stat $p;
                    my $mine = slurp($p);
                    my $h = sha256_hex($mine);
                    remember_version($st, $k, $h);
                    if (!grep { $_ eq $e->{h} } @{ $st->{versions}{$k} }) {
                        my $d = $fetch->($e);
                        my $newer = grep { $_ eq $h } @{ $e->{was} || [] };    # they started from our version
                        my $copy = "$WORK/sync-kept/" . strftime('%Y%m%d-%H%M%S', localtime) . '/' . bytes($k);
                        make_path(dirname($copy));
                        spew($copy, $newer ? $mine : $d);
                        if ($newer) { put_text($p, $d, $e->{t}, \@s); remember_version($st, $k, (grep { /\A[0-9a-f]{64}\z/ } @{ $e->{was} }), $e->{h}); $n{notes}++ }
                        else { remember_version($st, $k, $e->{h}, $h); push @both, "$k was changed on both computers. Yours stays; the one from $ix->{name} is saved as " . shown($copy) }
                    }
                }
                $seen->{ $e->{p} } = $e->{b};
                1;
            } or do { chomp(my $x = chars($@)); push @problems, $x };
        }

        if ($code && $ix->{sources}) {
            my $got = code_receive($c, $st, $ix, $conv, $all);
            keep_syncing($ix, $conv);
            $cn{$_} += $got->{n}{$_} for keys %{ $got->{n} };
            push @both, @{ $got->{say} };
            push @problems, @{ $got->{problems} };
            push @kept, $got->{kept} if $got->{kept};
            $nowhere{$_} = $ix->{name} for keys %{ $got->{nowhere} };
        }

        next unless $app;
        for my $r (@{ $ix->{records} }) {
            next if ref $r->{doc} ne 'HASH' || ($r->{doc}{cliSessionId} // '') !~ /\A$UUID\z/;
            my $cwd = $conv->($r->{cwd} // '') // next;
            my $id = $as->{ $r->{doc}{cliSessionId} } // $r->{doc}{cliSessionId};
            next unless $ids->{$id};
            my $new = localized_record($r->{doc}, $conv, $acct);
            delete $new->{bridgeSessionIds};    # two computers must not answer the same Remote Control link
            $new->{cliSessionId} = $id;
            my $here = $recs->{ $r->{file} };
            my $listed = grep { $_->[0]{doc}{cliSessionId} eq $id } values %$recs;
            my ($file, $title) = ($r->{file}, $new->{title} // '(untitled)');
            if ($here) {
                my $old = $here->[0]{doc};
                my $cleared = grep { !ref && ($as->{$_} // $_) eq $old->{cliSessionId} } @{ ref $new->{priorCliSessionIds} eq 'ARRAY' ? $new->{priorCliSessionIds} : [] };
                my $same = $old->{cliSessionId} eq $id;
                if ($same || $cleared) {
                    my $changed;
                    for my $copy (@$here) {
                        my $doc = $copy->{doc};
                        my $before = to_json($doc);
                        if (($ahead{$id} || $cleared) && ($new->{lastActivityAt} // 0) >= ($doc->{lastActivityAt} // 0)) {
                            for (@PROGRESS) { if (exists $new->{$_}) { $doc->{$_} = $new->{$_} } else { delete $doc->{$_} } }
                        }
                        for my $k (@CHOICES) {
                            my ($a, $b) = ($r->{choice}{$k}, $st->{choice}{$file}{$k});
                            next unless $same && $a && exists $new->{$k} && $a->{t} > $b->{t} && $a->{v} ne $b->{v};
                            $doc->{$k} = $new->{$k};
                        }
                        next if to_json($doc) eq $before;
                        spew($copy->{path}, to_json($doc));
                        $changed = 1;
                    }
                    if ($same) { for my $k (@CHOICES) { my ($a, $b) = ($r->{choice}{$k}, $st->{choice}{$file}{$k}); $st->{choice}{$file}{$k} = { %$a } if $a && $a->{t} > $b->{t} } }
                    $n{updated}++ if $changed;
                    next;
                }
                next if $listed || grep { !ref && $_ eq $id } @{ ref $old->{priorCliSessionIds} eq 'ARRAY' ? $old->{priorCliSessionIds} : [] };
                push @both, "\"$title\" was continued on both computers. Both are in your list; the other one is \"$title (from $ix->{name})\"";
                $file = 'local_' . name_uuid('record', $id) . '.json';
                @$new{qw(sessionId title)} = ($file =~ s/\.json\z//r, "$title (from $ix->{name})");
                next if $recs->{$file};
            }
            elsif ($listed) { next }
            next if $st->{known}{$file};    # deleted here
            next unless key($ids->{$id}, $win) eq key("$CLAUDE/projects/" . enc($cwd) . "/$id.jsonl", $win);    # the app wouldn't find it
            my $d = "$app/claude-code-sessions/" . ($acct ? "$acct->[0]/$acct->[1]" : "$r->{account}/$r->{org}");
            make_path($d);
            spew("$d/$file", to_json($new));
            $recs->{$file} = [{ path => "$d/$file", doc => $new }];
            $st->{choice}{$file} = { map { $_ => { v => plain($new->{$_}), t => $file eq $r->{file} && $r->{choice}{$_} ? $r->{choice}{$_}{t} : 0 } } @CHOICES };
            say_("  + $new->{title}");
        }
    }
    my @got = (($n{new} ? plural($n{new}, 'new conversation') : ()), ($n{continued} ? "$n{continued} continued" : ()), ($n{both} ? "$n{both} kept as a second copy" : ()),
        ($n{notes} ? plural($n{notes}, 'notes file') : ()), ($n{updated} ? plural($n{updated}, 'app session') . ' updated' : ()));
    say_("Received:  ", @got ? join(', ', @got) : 'nothing new');
    if ($code) {
        my @c = (($cn{files} ? plural($cn{files}, 'file') : ()), ($cn{deleted} ? "$cn{deleted} deleted" : ()), ($cn{repos} ? "git history of $cn{repos}" : ()));
        say_("Received code:  ", @c ? join(', ', @c) : 'nothing new');
        say_("  ", plural($cn{clash}, 'file'), " differed on both computers. The latest edit was used.") if $cn{clash};
        say_("  Replaced and deleted files are saved in ", shown($_)) for @kept;
    }
    say_("  $_") for @both;
    my $how = $opt{progress} ? 'Choose one in the list of folders.' : 'Set one with --map.';
    say_("  ! $_ (from $nowhere{$_}) has no place on this computer yet, so it was SKIPPED. $how") for sort keys %nowhere;
    my %once;
    say_("  ! $_") for grep { !$once{$_}++ } @problems;
}

# ---------------------------------------------------------------- sync: code
# Every git repository, and every project folder without one, is a "unit". Files are stored in packs of
# about 32 MB, so thousands of small files don't become thousands of uploads, and only new content is sent.
# Each file remembers the versions it had before, which shows who started from whose version.
my $PACK = 32 * 1024 * 1024;

sub code_hash {    # [hash of the whole file, hashes of its parts]; read only when size or date changed
    my ($st, $p) = @_;
    my $now = time;
    my @s = stat $p or return;
    my $c = $st->{codeseen}{$p};
    return $c if same_file($c, \@s);
    my $d = eval { slurp($p) } // return;
    my @part = length $d <= $PACK ? () : map { sha256_hex(substr $d, $_ * $PACK, $PACK) } 0 .. int((length($d) - 1) / $PACK);
    return $st->{codeseen}{$p} = { s => $s[7], m => $s[9], t => $now, h => sha256_hex($d), @part ? (parts => \@part) : () };
}

sub git_state {    # what this repository has committed: branches, tags, stash and the current branch
    my $dir = shift;
    my %r = map { /^(\S+) (\S+)$/ ? ($1 => $2) : () } git_out($dir, 'for-each-ref', '--format=%(refname) %(objectname)', 'refs/heads', 'refs/tags', 'refs/stash');
    my $head = eval { slurp("$dir/.git/HEAD") } // '';
    return { refs => \%r, id => sha256_hex(to_json([$head, \%r])) };
}

sub code_units {    # everything to sync here: { root, dir, files => [relative paths], repo }
    my $inv = shift;
    my ($in) = code_roots($inv);
    my $sep = $OS eq 'windows' ? '\\' : '/';
    my @u;
    for my $root (@$in) {
        my $dir = phys(bytes($root));
        my $s = survey_code($dir, $WORK, $CLAUDE, $VAULT, map { phys(bytes($_)) } @{ $opt{leave} || [] });
        my @repo = sort { length $b <=> length $a } map { length $_ > length $dir ? substr($_, length($dir) + 1) : '' } @{ $s->{repos} };
        my %f;
        for my $p (@{ $s->{files} }) {
            next if $p =~ m{(?:^|/)\.git/(?:.*\.lock|gc\.(?:log|pid)|FETCH_HEAD)$} || $p =~ /\.sessionferry-tmp$/;
            my $r = (grep { $_ eq '' || index($p, "$_/") == 0 } @repo)[0];
            push @{ $f{ defined $r ? "r$r" : '-' } }, defined $r && $r ne '' ? substr($p, length($r) + 1) : $p;
        }
        for my $k (sort keys %f) {
            my $r = $k =~ /^r(.+)/s ? $1 : '';
            (my $native = chars($r)) =~ s{/}{$sep}g;
            push @u, { root => $r eq '' ? $root : canon($root, $OS eq 'windows') . $sep . $native, dir => $r eq '' ? $dir : "$dir/$r", files => $f{$k}, repo => $k eq '-' ? 0 : 1 };
        }
    }
    my @own;    # your own instructions, commands, agents and skills for Claude
    for my $n (qw(CLAUDE.md agents commands skills)) {
        my $p = "$CLAUDE/$n";
        next if -l $p;
        if (-f $p) { push @own, $n } elsif (-d _) { push @own, map { "$n/$_" } @{ survey_code($p)->{files} } }
    }
    push @u, { root => '@claude', dir => $CLAUDE, files => \@own, repo => 0 } if @own;
    return @u;
}

sub notice_code {    # compare with the last sync, so edits and deletions made since then are known
    my ($st, $u) = @_;
    my $last = $st->{code}{ $u->{root} } ||= {};
    my $was  = $st->{codewas}{ $u->{root} } ||= {};
    my $gone = $st->{codegone}{ $u->{root} } ||= {};
    my %now;
    for my $p (grep { !m{^\.git/} } @{ $u->{files} }) {
        my $c = code_hash($st, "$u->{dir}/$p") or next;
        my $k = chars($p);
        $now{$k} = $c->{h};
        if (my $g = delete $gone->{$k}) { $was->{$k} = $g }
        add_version($was, $k, $last->{$k}) if $last->{$k} && $last->{$k} ne $c->{h};
        $was->{$k} = [grep { $_ ne $c->{h} } @{ $was->{$k} }] if $was->{$k};
    }
    for my $k (grep { !exists $now{$_} } keys %$last) {
        next if -e "$u->{dir}/" . bytes($k);    # only left out of the sync, not deleted
        $gone->{$k} = [@{ delete $was->{$k} || [] }, $last->{$k}];
    }
    $st->{code}{ $u->{root} } = \%now;
    if ($u->{repo}) {
        $u->{git} = git_state($u->{dir});
        my $g = $st->{git}{ $u->{root} } ||= { id => $u->{git}{id}, was => [] };
        if ($g->{id} ne $u->{git}{id}) { $g->{was} = [(grep { $_ ne $u->{git}{id} } @{ $g->{was} }, $g->{id})]; $g->{id} = $u->{git}{id} }
        splice @{ $g->{was} }, 0, @{ $g->{was} } - 50 if @{ $g->{was} } > 50;
    }
}
sub add_version { my ($w, $k, @h) = @_; my %new = map { $_ => 1 } @h; my @l = ((grep { !$new{$_} } @{ $w->{$k} || [] }), @h); splice @l, 0, @l - 20 if @l > 20; $w->{$k} = \@l }

sub code_send {    # returns what the list says about code; marks the packs it needs as used
    my ($st, $inv, $me, $used) = @_;
    my $packs = $st->{packs} ||= {};
    delete $packs->{$_} for grep { !-f "$me/b/$_" } keys %$packs;
    my %in;
    for my $b (keys %$packs) { next if $st->{repack}{$b}; $in{ $_->[0] } = $b for @{ $packs->{$b} } }
    my ($buf, @buf, %live, @out, @problems) = ('');
    my ($n, $bytes) = (0, 0);
    my $flush = sub {
        return if !@buf;
        my $b = hmac_sha256_hex(sha256_hex($buf), $key{name});
        spew("$me/b/$b", my $x = seal("file $b", $buf));
        $packs->{$b} = [@buf];
        $in{ $_->[0] } = $b for @buf;
        $bytes += length $x;
        ($buf, @buf) = ('');
    };
    for my $u (code_units($inv)) {
        notice_code($st, $u);
        my @files;
        for my $p (@{ $u->{files} }) {
            my $full = "$u->{dir}/$p";
            my $c = code_hash($st, $full);
            if (!$c) { push @problems, shown($full) . " couldn't be read, so it wasn't sent"; next }
            my @part = @{ $c->{parts} || [$c->{h}] };
            if (grep { !$in{$_} } @part) {
                my $d = eval { slurp($full) } // next;
                if (sha256_hex($d) ne $c->{h}) { push @problems, shown($full) . " is changing right now, so it wasn't sent"; next }
                for my $i (0 .. $#part) {
                    next if $in{ $part[$i] };
                    my $x = substr $d, $i * $PACK, $PACK;
                    $flush->() if @buf && length($buf) + length($x) > $PACK;
                    $buf .= $x;
                    push @buf, [$part[$i], length $x];
                    $in{ $part[$i] } = 'soon';
                }
                $n++;
            }
            $live{$_} = 1 for @part;
            push @files, [chars($p), $c->{h}, $c->{m}, -x $full ? 1 : 0, $c->{parts} ? $c->{parts} : ()];
        }
        my %e = (root => $u->{root}, repo => $u->{repo}, files => \@files, gone => $st->{codegone}{ $u->{root} },
            was => { map { @{ $st->{codewas}{ $u->{root} }{$_} } ? ($_ => $st->{codewas}{ $u->{root} }{$_}) : () } keys %{ $st->{codewas}{ $u->{root} } } });
        if ($u->{repo}) {
            @e{qw(refs git gitwas)} = ($u->{git}{refs}, $u->{git}{id}, $st->{git}{ $u->{root} }{was});
            $e{crlf} = 1 if ((git_out($u->{dir}, 'config', 'core.autocrlf'))[0] // '') eq 'true';
        }
        push @out, \%e;
    }
    $flush->();
    $st->{repack} = {};
    for my $b (keys %$packs) {
        my ($all, $need) = (0, 0);
        for (@{ $packs->{$b} }) { $all += $_->[1]; $need += $_->[1] if $live{ $_->[0] } && $in{ $_->[0] } eq $b }
        if (!grep { $live{ $_->[0] } && $in{ $_->[0] } eq $b } @{ $packs->{$b} }) { delete $packs->{$b}; next }
        $used->{$b} = 1;
        $st->{repack}{$b} = 1 if $all > 4e6 && $need < $all / 2;    # mostly outdated: written afresh next time
    }
    delete $st->{codeseen}{$_} for grep { !-e } keys %{ $st->{codeseen} };
    return ({ units => \@out, packs => { %$packs } }, $n, $bytes, @problems);
}

sub safe_code_path { my $p = shift; return $p !~ m{\A/|//|/\z|[\\\0-\x1f]|\A\z} && !($OS eq 'windows' && $p =~ /[:*?"<>|]/) && !grep { /\A\.{1,2}\z/ } split m{/}, $p }

sub code_receive {
    my ($c, $st, $ix, $conv, $all) = @_;
    my $code = $ix->{sources} or return;
    my (%n, @say, @problems, %nowhere);
    my %pack;
    for my $b (keys %{ $code->{packs} }) { $pack{ $_->[0] } //= $b for @{ $code->{packs}{$b} } }
    my $me = device_dir($c->{id});
    make_path("$me/b");
    my (%data, @open);    # the packs in use; opening one takes about a second
    my $piece = sub {    # one stored part; packs are kept, so this computer needn't upload them again
        my $h = shift;
        my $b = $pack{$h} // die "a file is still arriving. Sync again in a minute.\n";
        die "unexpected pack name\n" unless $b =~ /\A[0-9a-f]{64}\z/;
        if (!defined $data{$b}) {
            my $sealed = eval { slurp("$me/b/$b") } // eval { read_shared(device_dir($ix->{id}) . "/b/$b") } // die "a file is still arriving. Sync again in a minute.\n";
            $data{$b} = unseal("file $b", \$sealed) // die "a file is damaged or still arriving. Sync again in a minute.\n";
            push @open, $b;
            delete $data{ shift @open } if @open > 4;
            if (!-f "$me/b/$b") { spew("$me/b/$b", $sealed); $st->{packs}{$b} = $code->{packs}{$b} }
        }
        my $at = 0;
        for (@{ $code->{packs}{$b} }) { return substr $data{$b}, $at, $_->[1] if $_->[0] eq $h; $at += $_->[1] }
        die "a file is damaged\n";
    };
    my %linked;
    my $write = sub {
        my ($dir, $e) = @_;
        my $p = "$dir/" . bytes($e->[0]);
        for (my $d = dirname($p); length $d > length $dir; $d = dirname($d)) { die shown($p) . " is behind a link, so it was left alone\n" if $linked{$d} //= -l $d ? 1 : 0 }
        die shown($p) . " is a link or folder here, so it was left alone\n" if -l $p || -d $p;
        my $x = join '', map { $piece->($_) } @{ $e->[4] || [$e->[1]] };
        die shown($p) . " arrived damaged\n" if sha256_hex($x) ne $e->[1];
        make_path(dirname($p));
        chmod 0644, $p if -e $p && !-w _;
        spew($p, $x);
        chmod($e->[3] ? 0755 : 0644, $p);
        utime $e->[2], $e->[2], $p;
        my @s = stat $p;
        $st->{codeseen}{$p} = { s => $s[7], m => $s[9], t => time, h => $e->[1], $e->[4] ? (parts => $e->[4]) : () };
    };
    my $stamp = strftime('%Y%m%d-%H%M%S', localtime);
    my $keep = sub {    # nothing is thrown away: what gets replaced or deleted goes here
        my ($dir, $p, $data) = @_;
        my $to = "$WORK/sync-kept/$stamp/" . basename($dir) . "/$p";
        make_path(dirname($to));
        if (defined $data) { spew($to, $data) } else { copy("$dir/$p", $to) or die "$to: $!\n" }
        $n{kept}++;
    };

    my $umask = umask 022;    # code keeps ordinary permissions
    for my $u (sort { length $a->{root} <=> length $b->{root} } @{ $code->{units} }) {
        my $sum = sha256_hex(to_json($u));
        my $mark = "code $u->{root}";
        next if ($st->{seen}{ $ix->{id} }{$mark} // '') eq $sum;
        my $root = $u->{root} eq '@claude' ? '@claude' : $conv->($u->{root});
        if (!defined $root) { $nowhere{ $u->{root} } = 1 if !defined $all->($u->{root}); next }
        my $dir = $root eq '@claude' ? $CLAUDE : phys(bytes($root));
        my $win = $OS eq 'windows';
        if ($root ne '@claude' && (under($NATIVE_HOME, $root, $win) || under($dir, $CLAUDE, $win) || under($dir, $WORK, $win))) { push @problems, "$root can't hold code, so it was left alone"; next }
        my $bad = 0;
        my $try = sub { my ($do) = @_; return 1 if eval { $do->(); 1 }; chomp(my $x = chars($@)); push @problems, $x; $bad = 1; return 0 };
        my (@git, @work);
        for my $e (@{ $u->{files} }) {
            if (!safe_code_path($e->[0]) || $root eq '@claude' && $e->[0] !~ m{\A(?:CLAUDE\.md\z|(?:agents|commands|skills)/)}) { push @problems, "$e->[0] can't be stored on this computer"; next }
            if ($e->[0] =~ m{\A\.git/}) { push @git, $e } else { push @work, $e }
        }
        my %pos = map { my $e = $_; ($e->[0] => $pack{ ($e->[4] || [$e->[1]])->[0] } // '') } @git, @work;
        @$_ = sort { $pos{ $a->[0] } cmp $pos{ $b->[0] } } @$_ for \@git, \@work;

        # What was committed: take theirs, keep ours, or, if both moved on, keep ours and add theirs beside it.
        if (@git) {
            my $new = !-e "$dir/.git";
            if (!$new && !-d "$dir/.git") { push @problems, "$root is a linked git worktree here, so it was left alone"; next }
            my $mine = $new ? undef : git_state($dir);
            my $lg = $st->{git}{$root};
            my @was = $lg ? (@{ $lg->{was} }, $lg->{id}) : ();
            my $act = $new ? 'take' : $mine->{id} eq $u->{git} ? 'same' : (grep { $_ eq $mine->{id} } @{ $u->{gitwas} || [] }) ? 'take' : (grep { $_ eq $u->{git} } @was) ? 'ours' : 'compare';
            if ($act eq 'take' || $act eq 'compare') {
                for my $e (grep { $_->[0] =~ m{\A\.git/objects/} } @git) { next if -e "$dir/$e->[0]"; $try->(sub { $write->($dir, $e) }) or last }
                next if $bad;
            }
            if ($act eq 'compare') {
                my $ahead = sub { my ($x, $y) = @_; return !grep { my $o = $y->{$_}; !defined $o || $x->{$_} ne $o && (/^refs\/stash/ || system("git -C '" . ($dir =~ s/'/'\\''/gr) . "' merge-base --is-ancestor $x->{$_} $o >/dev/null 2>&1") != 0) } keys %$x };
                my %theirs = map { m{\Arefs/[\w./+\@-]+\z} && $u->{refs}{$_} =~ /\A[0-9a-f]{40,64}\z/ ? ($_ => $u->{refs}{$_}) : () } keys %{ $u->{refs} };
                $act = $ahead->($mine->{refs}, \%theirs) ? 'take' : $ahead->(\%theirs, $mine->{refs}) ? 'ours' : 'both';
                if ($act eq 'both') {
                    (my $pc = $ix->{name}) =~ s/[^A-Za-z0-9_-]+/-/g;
                    for (grep { m{\Arefs/heads/} && ($mine->{refs}{$_} // '') ne $theirs{$_} } keys %theirs) { my ($b) = m{\Arefs/heads/(.+)}; git_out($dir, 'update-ref', "refs/remotes/$pc/$b", $theirs{$_}) }
                    push @say, "$root has different commits on both computers. Yours stay; the other ones are there as $pc/<branch>, ready to merge. Uncommitted edits from $ix->{name} were not brought in";
                    $st->{seen}{ $ix->{id} }{$mark} = $sum;
                    next;
                }
            }
            if ($act eq 'take') {
                for my $e (grep { $_->[0] !~ m{\A\.git/objects/} && ($new || $_->[0] ne '.git/config') } @git) { $try->(sub { $write->($dir, $e) }) or last }
                next if $bad;
                make_path("$dir/.git/objects", "$dir/.git/refs");
                my %there = map { bytes($_->[0]) => 1 } @git;
                File::Find::find({ no_chdir => 1, wanted => sub { my $r = substr $_, length($dir) + 1; unlink $_ if -f && !$there{$r} } }, "$dir/.git/refs");
                my $now = git_state($dir)->{id};
                $st->{git}{$root} = { id => $now, was => [grep { $_ ne $now } @{ $u->{gitwas} || [] }, @was, $mine ? $mine->{id} : ()] };
                $n{repos}++;
            }
            if ($u->{crlf} && !$win && !git_out($dir, 'config', '--local', 'core.autocrlf')) { if (open my $h, '>>:raw', "$dir/.git/config") { print {$h} "\n[core]\n\tautocrlf = true\n"; close $h } }
        }

        my $last = $st->{code}{$root} ||= {};
        my $was  = $st->{codewas}{$root} ||= {};
        my $gone = $st->{codegone}{$root} ||= {};
        for my $e (@work) {
            my ($k, $h, $time) = @$e;
            my $p = "$dir/" . bytes($k);
            my @theirs = @{ $u->{was}{$k} || [] };
            $try->(sub {
                if (!-e $p && !-l $p) {
                    return if $gone->{$k} && grep { $_ eq $h } @{ $gone->{$k} };    # deleted here since
                    $write->($dir, $e);
                }
                else {
                    my $mine = -f $p ? code_hash($st, $p) : undef;
                    die shown($p) . " is a link or folder here, so it was left alone\n" unless $mine;
                    if ($mine->{h} eq $h) { $last->{$k} = $h; return }
                    return if grep { $_ eq $h } @{ $was->{$k} || [] };
                    my $newer = grep { $_ eq $mine->{h} } @theirs;
                    if (!$newer) {    # changed on both, or never synced before: the latest edit wins
                        if ($time <= $mine->{m}) {
                            $keep->($dir, bytes($k), join '', map { $piece->($_) } @{ $e->[4] || [$h] });
                            add_version($was, $k, $h);
                            $last->{$k} = $mine->{h};
                            $n{clash}++;
                            return;
                        }
                        $n{clash}++;
                    }
                    $keep->($dir, bytes($k));
                    push @theirs, $mine->{h};
                    $write->($dir, $e);
                }
                add_version($was, $k, grep { $_ ne $h } @theirs);
                delete $gone->{$k};
                $last->{$k} = $h;
                $n{files}++;
            });
        }
        for my $k (sort keys %{ $u->{gone} || {} }) {
            next if !safe_code_path($k) || $k =~ m{\A\.git(?:/|\z)}i || $root eq '@claude' && $k !~ m{\A(?:CLAUDE\.md\z|(?:agents|commands|skills)/)};
            my $p = "$dir/" . bytes($k);
            next if -l $p || !-f $p;
            my $mine = code_hash($st, $p) or next;
            next unless grep { $_ eq $mine->{h} } @{ $u->{gone}{$k} };    # edited here since: it stays
            $try->(sub { $keep->($dir, bytes($k)); unlink $p or die shown($p) . ": $!\n"; delete $last->{$k}; $gone->{$k} = $u->{gone}{$k}; $n{deleted}++ });
        }
        $st->{seen}{ $ix->{id} }{$mark} = $sum unless $bad;
        $n{places}++;
    }
    umask $umask;
    return { n => \%n, say => \@say, problems => \@problems, nowhere => \%nowhere, kept => $n{kept} ? "$WORK/sync-kept/$stamp" : undef };
}

# ---------------------------------------------------------------- sync: commands
sub launcher_path { my $n = shift; return "$WORK/$n." . ($OS eq 'windows' ? 'cmd' : $OS eq 'macos' ? 'command' : 'sh') }

sub load_sync {
    my $c = -f $CONF ? eval { from_json(slurp($CONF)) } : undef;
    stop("Sync isn't set up on this computer yet. Run  /sessionferry:sync  in Claude Code.") unless ref $c eq 'HASH' && ($c->{folder} || $c->{repo}) && $c->{id};
    ($REPO, $GH) = @$c{qw(repo gh)};
    @opt{qw(account retention no-app)} = @$c{qw(account retention no_app)};
    $opt{project} = [map { bytes($_) } @{ $c->{project} }];
    @opt{qw(extra leave)} = map { [@{ $c->{$_} || [] }] } qw(extra leave);
    $opt{'app-dir'} = bytes($c->{app_dir}) if $c->{app_dir};
    $CLAUDE = bytes($c->{claude_dir}) if $c->{claude_dir};
    return $c;
}

sub run_sync_setup {
    my $c = -f $CONF ? eval { from_json(slurp($CONF)) } || {} : {};
    stop("Choose one of --github, --repo and --folder") if 1 < grep { $_ } @opt{qw(github repo folder)};
    my ($folder, $repo, $gh) = @$c{qw(folder repo gh)};
    if ($opt{github}) { ($repo, $gh) = github_repo(); $folder = undef }
    elsif (defined $opt{repo}) {
        ($repo, $gh, $folder) = chars($opt{repo});
        stop("Leave the password or token out of the address. Sign in with  gh auth login  instead.") if $repo =~ m{^\w+://[^/@]*:[^/@]*@};
        stop("--repo needs the address of a git repository, such as https://github.com/you/sessionferry-data.git") unless $repo =~ m{^(?:https://\w|ssh://\w|\w[\w.-]*@[\w.-]+:|/|[A-Za-z]:[\\/])};
    }
    elsif (defined $opt{folder}) {
        ($folder, $repo, $gh) = canon(chars($opt{folder}), $OS eq 'windows');
        stop("--folder needs a full path") unless $folder =~ m{^(?:/|[A-Za-z]:[\\/]|\\\\)};
        stop("That folder doesn't exist: $folder") unless -d phys(bytes($folder));
        stop("Choose a folder outside Claude's own: $folder") if under($folder, chars($CLAUDE), $OS eq 'windows');
    }
    stop("Where should it sync? Use --github, --repo URL or --folder PATH") unless defined $folder || defined $repo;
    stop("git wasn't found.") if $repo && system('git --version >/dev/null 2>&1');
    stop("openssl wasn't found. It comes with macOS and Git for Windows; on Linux, install the openssl package.") if system('openssl version >/dev/null 2>&1');
    my %m = map { $_->[0] => $_ } @{ $c->{map} || [] };
    for my $x (map { chars($_) } @{ $opt{map} }) {
        my ($o, $n) = split /=/, $x, 2;
        my $full = qr{^(?:[A-Za-z]:[\\/]?|/|\\\\).};
        stop("--map needs OTHER=HERE with two full folder paths, not: $x") unless defined $n && $o =~ $full && $n =~ $full;
        $m{$o} = [$o, $n];
        $c->{map_changed} = 1;
    }
    my $moved = $c->{id} && ($c->{repo} // $c->{folder}) ne ($repo // $folder);
    require Sys::Hostname;
    my $name = chars(Sys::Hostname::hostname() // $OS);
    $name =~ s/\..*//s;
    umask 077;
    make_path($WORK);
    if ($repo) { ($REPO, $GH) = ($repo, $gh); remove_tree($GIT, $SHARED) if $moved; repo_fetch() }    # find sign-in problems now, not later
    spew($CONF, pretty({ folder => $folder, repo => $repo, gh => $gh, id => $c->{id} // random_hex(8), name => $c->{name} // $name, map => [map { $m{$_} } sort keys %m],
        project => @{ $opt{project} } ? [map { chars($_) } @{ $opt{project} }] : $c->{project} || [], extra => $c->{extra} || [], leave => $c->{leave} || [], account => $opt{account} // $c->{account},
        code => $opt{code} && ($c->{code} // 1) ? 1 : 0, retention => $opt{retention} && ($c->{retention} // 1) ? 1 : 0, no_app => $opt{'no-app'} || $c->{no_app} ? 1 : 0,
        claude_dir => $opt{'claude-dir'} ? chars($CLAUDE) : $c->{claude_dir}, app_dir => $opt{'app-dir'} ? chars(phys($opt{'app-dir'})) : $c->{app_dir} }));
    unlink $KEYFILE, $STATE if $moved;
    my $go = write_launcher('sync-sessions', 'sync --wait');
    say_("Sync is set up on this computer.");
    say_($repo ? "  Private repository:  $repo" : "  Shared folder:  $folder");
    say_("  Syncs:  your chats", $opt{code} && ($c->{code} // 1) ? ", your project folders with everything in them (.env files too), and Claude's notes" : " and Claude's notes, not your code");
    say_("  Only projects:  $_") for map { chars($_) } @{ $opt{project} };
    say_("\nTo sync, on each computer:");
    say_("  1. Quit the Claude app completely.");
    say_($OS eq 'linux' ? "  2. Run:  bash \"" . chars($go) . '"' : "  2. Double-click:  " . shown($go));
    say_("  3. When it says Done, open the Claude app.");
    say_("\nThe first time, it asks for a passphrase. Type it in that window, never in a Claude chat.") unless -f $KEYFILE;
}

sub run_push { run_easy('send-only') }
sub run_pull { run_easy('wait') }
sub run_easy {    # one command: set up what is missing, then sync
    if (!-f $CONF) {
        $opt{github} = 1 unless grep { defined $opt{$_} } qw(repo folder);
        run_sync_setup();
        say_('');
    }
    $opt{ $_[0] } = 1;
    run_sync();
    open_claude() if $_[0] eq 'wait';
}

sub run_sync {
    my $c = load_sync();
    umask 077;    # conversations are private
    write_launcher('sync-sessions', 'sync --wait') if slurp($0) ne (eval { slurp("$WORK/sessionferry.pl") } // '');    # after a plugin update
    open my $lock, '>', "$WORK/sync.lock" or stop("Couldn't write to ", chars($WORK), ": $!");
    flock $lock, LOCK_EX | LOCK_NB or stop("A sync is already running.");
    step('Connecting...');
    open_vault($c);
    my $st = -f $STATE ? eval { from_json(slurp($STATE)) } : {};
    stop("Couldn't read ", shown($STATE), ". Delete it to start sync afresh.") unless ref $st eq 'HASH';
    my $ok = eval {
        if ($opt{'send-only'}) {
            sync_send($c, $st);
            for my $ix (others($c)) {
                my $n = grep { $_->{p} =~ m{\A[^/]+/$UUID\.jsonl\z} && ($st->{seen}{ $ix->{id} }{ $_->{p} } // '') ne $_->{b} } @{ $ix->{files} };
                say_("Waiting:   ", plural($n, 'changed conversation'), " from $ix->{name}") if $n;
            }
        }
        else {
            if (app_running()) {
                stop("The Claude app is still open. Quit it completely, then run this again.") unless $opt{wait};
                say_("Quit the Claude app to continue. Waiting...");
                my $n = 0;
                while (app_running()) { stop("The Claude app is still open, so nothing was synced.") if ++$n > 300; sleep 2 }
                sleep 2;    # let it write its last files
            }
            my @from = others($c);
            if (@from) { protect_history() if $opt{retention}; sync_receive($c, $st, @from); $st->{got}{ $_->{id} } = $_->{created} for @from }
            else { say_("Received:  nothing yet. No other computer has synced to this folder.") }
            spew($STATE, to_json($st));
            sync_send($c, $st);
        }
        1;
    };
    my $err = $@;
    $st->{sent_at} = time if $ok;
    spew($STATE, to_json($st));
    stop($err) unless $ok;
    say_($opt{'send-only'} ? "\nDone. To bring in changes from your other computers, quit the Claude app and open  " . shown(launcher_path('sync-sessions'))
        : "\nDone. " . ($REPO ? '' : 'Let the cloud drive finish before you sync the other computer. ') . 'You can open the Claude app now.');
}

# ---------------------------------------------------------------- the window
# A small page in the browser, served by this script to this computer only. Every request needs a random token that
# only the opened page knows, so neither other computers nor websites in the same browser can use it.
my $UI = "$WORK/window.json";
my $REAL = !$ENV{SESSIONFERRY_OS};    # not a test imitating another computer

sub page_part { my $n = shift; our %part; if (!%part) { local $/; my $d = <DATA>; %part = $d =~ /^\@\@ (\w+)\n(.*?)(?=^\@\@ |\z)/msg } return $part{$n} }
sub step { say_('> ', @_) if $opt{progress} }

sub run_check {    # what the window should show, as one line of JSON
    my $out = sub { say_('= ' . chars(to_json(shift))) };
    return $out->({ state => 'setup', %{ folder_list({}, {}) } }) if !-f $CONF;
    my $c = load_sync();
    my $where = $c->{repo} // $c->{folder};
    $where = join '/', grep { length } (split m{/}, $where)[1 .. 9] if $c->{repo} && index($where, 'https://') == 0;
    if (!-f $KEYFILE && !$opt{unlock}) {
        my $v = $REPO ? repo_fetch() : -f phys(bytes($c->{folder})) . '/sessionferry-sync/vault.json';
        return $out->({ state => 'pass', first => $v ? 0 : 1, where => $where, %{ folder_list($c, {}) } });
    }
    open_vault($c);
    my $st = -f $STATE ? eval { from_json(slurp($STATE)) } || {} : {};
    my @from = others($c);
    $out->({ state => 'ready', where => $where, $st->{index} ? (sent => $st->{sent_at} // (stat device_dir($c->{id}) . '/index')[9]) : (), others => [map { { name => $_->{name}, at => $_->{created}, fresh => ($st->{got}{ $_->{id} } // '') eq $_->{created} ? 0 : 1 } } @from], %{ folder_list($c, $st, @from) } });
}

sub listed_folders {    # also those left out, even inside a folder that syncs
    my $inv = shift;
    my $win = $OS eq 'windows';
    my ($in, $not) = do { local $opt{leave} = []; code_roots($inv) };
    push @$in, grep { my $l = $_; -d phys(bytes($l)) && !grep { key($l, $win) eq key($_, $win) } @$in } @{ $opt{leave} || [] };
    return ($in, $not);
}

sub folder_list {    # for the Folders screen
    my ($c, $st, @from) = @_;
    my $win = $OS eq 'windows';
    my $inv = everything_here();
    my ($in, $not) = listed_folders($inv);
    my @only = @{ $c->{project} || [] };
    my $chats = sub { my $r = shift; my $n = 0; $n += $_->{sessions} for grep { defined $_->{cwd} && under($_->{cwd}, $r, $win) } @{ $inv->{projects} }; return $n };
    my @mine = map { my $p = $_; { path => $p, chats => $chats->($p), on => !left_out($p) && (!@only || grep { under($p, $_, $win) } @only, @{ $c->{extra} || [] }) ? 1 : 0 } } sort @$in;
    my @theirs;
    for my $ix (@from) {
        my $conv = places($c, $inv, $ix)->{conv};
        my $seen = $st->{seen}{ $ix->{id} } || {};
        for my $p (top_folders($ix)) {
            my $to = $conv->($p);
            next if defined $to && (grep { under($to, $_, $win) } @$in) || $seen->{"code $p"};
            push @theirs, { from => $ix->{name}, path => $p, defined $to ? (to => $to) : (), name => (split m{[\\/]}, $p)[-1] };
        }
    }
    return { mine => \@mine, theirs => \@theirs, home => $NATIVE_HOME, bare => (grep { key($_, $win) eq key($NATIVE_HOME, $win) } @$not) && !@{ $c->{extra} || [] } ? 1 : 0, code => $c->{code} // 1 };
}

sub good_folder {    # undef, or why this can't be a synced folder
    my $p = shift;
    my $win = $OS eq 'windows';
    return 'Choose a folder.' if ref $p || !defined $p || $p !~ m{^(?:/|[A-Za-z]:[\\/]|\\\\)} || $p =~ m{[\0-\x1f]|(?:^|[\\/])\.\.?(?:[\\/]|$)};
    return 'That is the whole drive. Choose a folder in it.' if $p =~ m{^(?:/+|[A-Za-z]:[\\/]*)$};
    return 'That is your whole home folder. Choose a project folder in it.' if under($NATIVE_HOME, $p, $win) || under($HOME, phys(bytes($p)), $win);
    return "Claude's and SessionFerry's own folders can't be chosen." if grep { under(phys(bytes($p)), $_, $win) || under($_, phys(bytes($p)), $win) } $CLAUDE, $WORK, map { phys(bytes("$NATIVE_HOME/$_")) } qw(.claude sessionferry-files);
    return undef;
}

sub change_folders {    # one choice on the Folders screen; undef, or what is wrong with it
    my $q = shift;
    my $win = $OS eq 'windows';
    my $c = load_sync();
    my ($op, $p) = ($q->{op} // '', $q->{path});
    if ($op eq 'add') {
        if (defined(my $why = good_folder($p))) { return $why }
        return "That folder doesn't exist." if !-d phys(bytes($p));
        $p = canon($p, $win);
        @{ $c->{leave} } = grep { !under($p, $_, $win) } @{ $c->{leave} };
        push @{ $c->{extra} }, $p unless grep { key($_, $win) eq key($p, $win) } @{ $c->{extra} };
    }
    elsif ($op eq 'switch') {
        my ($in) = listed_folders(everything_here());
        my ($r) = grep { !ref $p && $_ eq ($p // '') } @$in or return 'That folder is not in the list any more.';
        @{ $c->{leave} } = grep { !under($r, $_, $win) } @{ $c->{leave} };
        if (!$q->{on}) { push @{ $c->{leave} }, $r }
        elsif (@{ $c->{project} } && !grep { under($r, $_, $win) } @{ $c->{project} }) { push @{ $c->{project} }, $r }
    }
    elsif ($op eq 'place') {
        if (defined(my $why = good_folder($p))) { return $why }
        my $o = $q->{other};
        return 'Choose a folder.' if ref $o || ($o // '') !~ m{^(?:/|[A-Za-z]:[\\/]|\\\\).};
        $p = canon($p, $win);
        @{ $c->{map} } = ((grep { $_->[0] ne $o } @{ $c->{map} }), [$o, $p]);
    }
    else { return 'Unknown choice.' }
    spew($CONF, pretty($c));
    return undef;
}

sub look_in {    # the folders in a folder, to choose one
    my $p = shift;
    my $win = $OS eq 'windows';
    $p = $NATIVE_HOME if ref $p || !defined $p;
    if ($p eq '') { return { path => '', dirs => [map { { name => "$_:", path => "$_:\\" } } grep { -d "$_:/" } 'A' .. 'Z'] } if $win; $p = '/' }
    my $sep = $win ? '\\' : '/';
    my $disk = phys(bytes($p));
    return { error => "That folder can't be opened." } unless $p =~ m{^(?:/|[A-Za-z]:[\\/]|\\\\)} && $p !~ m{[\0-\x1f]} && opendir(my $h, $disk);
    my $base = $p =~ m{[\\/]$} ? $p : $p . $sep;
    my @d = sort { lc $a cmp lc $b } map { chars($_) } grep { !/^[.\$]/ && $_ ne 'node_modules' && $_ ne 'sessionferry-files' && $_ ne 'System Volume Information' && -d "$disk/$_" } readdir $h;
    closedir $h;
    my $up = $p =~ m{^[A-Za-z]:[\\/]?$} ? '' : $p =~ m{^/$} ? undef : $p =~ m{^(.*[\\/])[^\\/]+[\\/]?$} ? $1 : undef;
    $up =~ s{(?<=[^:\\/])[\\/]$}{} if defined $up;
    return { path => $p, defined $up ? (up => $up) : (), more => @d > 500 ? 1 : 0, dirs => [map { { name => $_, path => "$base$_" } } splice @d, 0, 500] };
}

sub open_claude {
    return if !$REAL || $opt{'ignore-running'};
    if ($OS eq 'macos') { system('open', '-a', 'Claude') }
    elsif ($OS eq 'windows') { system('powershell.exe', '-NoProfile', '-NonInteractive', '-Command', q{$a = (Get-StartApps | Where-Object Name -eq 'Claude' | Select-Object -First 1).AppID; if ($a) { Start-Process explorer.exe "shell:AppsFolder\$a" }}) }
}

sub open_page {
    my $url = shift;
    return say_("Open  $url") if $opt{'no-open'};
    local $ENV{MSYS2_ARG_CONV_EXCL} = '*';
    if ($OS eq 'windows') {    # Edge comes with Windows and can show a page as a plain window
        my ($edge) = grep { -f } map { "$_/Microsoft/Edge/Application/msedge.exe" } map { phys($_) } grep { $_ } @ENV{'ProgramFiles(x86)', 'PROGRAMFILES'}, 'C:/Program Files (x86)', 'C:/Program Files';
        my @go = $edge ? ($edge, "--app=$url", '--window-size=500,800', '--no-first-run') : ('rundll32.exe', 'url.dll,FileProtocolHandler', $url);
        my $pid = fork // return;
        if (!$pid) { open STDOUT, '>', '/dev/null'; open STDERR, '>', '/dev/null'; exec @go or POSIX::_exit(1) }
    }
    else { system($OS eq 'macos' ? 'open' : 'xdg-open', $url) }
}

sub ask_window {    # talk to a window that is already open
    my ($w, $path) = @_;
    my $s = IO::Socket::INET->new(PeerAddr => '127.0.0.1', PeerPort => $w->{port}, Proto => 'tcp', Timeout => 2) or return;
    print {$s} "POST /api/$path HTTP/1.1\r\nHost: 127.0.0.1:$w->{port}\r\nX-Token: $w->{token}\r\nContent-Length: 2\r\n\r\n{}";
    my $got = '';
    while (IO::Select->new($s)->can_read(3) && sysread $s, my $x, 65536) { $got .= $x }
    return $got =~ /\AHTTP\/1\.1 200 .*?\r\n\r\n(.*)\z/s ? eval { from_json($1) } : undef;
}

sub run_window {
    require IO::Socket::INET;
    require IO::Select;
    umask 077;
    make_path($WORK);
    if (my $w = -f $UI ? eval { from_json(slurp($UI)) } : undef) {
        my $s = ask_window($w, 'state');
        if ($s && ($s->{version} eq $VERSION || $s->{job} && $s->{job}{running})) { return open_page("http://127.0.0.1:$w->{port}/#$w->{token}") }
        ask_window($w, 'quit') if $s;
    }
    my $srv = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0, Proto => 'tcp', Listen => 16) or stop("Couldn't open the window: $!");
    my ($port, $token) = ($srv->sockport, random_hex(16));
    spew($UI, to_json({ port => $port, token => $token }));
    require Sys::Hostname;
    (my $name = chars(Sys::Hostname::hostname() // $OS)) =~ s/\..*//s;
    local $SIG{PIPE} = 'IGNORE';
    my $log = "$WORK/window.log";
    my ($job, $info, $quit, $idle) = (undef, undef, 0, 0);

    my $start = sub {
        my ($do, $pass) = @_;
        my @a = { send => ['push'], get => ['pull'], setup => ['sync-setup', '--github'], check => ['check'], unlock => ['check', '--unlock'] }->{$do};
        push @{ $a[0] }, '--ignore-running' if $opt{'ignore-running'};
        pipe my $r, my $w or die "$!\n";
        my $pid = fork // die "$!\n";
        if (!$pid) {
            close $w;
            close $srv;
            open STDIN, '<&', $r;
            open STDOUT, '>', $log;
            open STDERR, '>&', \*STDOUT;
            exec $^X, $0, @{ $a[0] }, '--progress', '--passphrase-stdin' or POSIX::_exit(127);
        }
        close $r;
        syswrite $w, encode('UTF-8', $pass) . "\n" if defined $pass;
        close $w;
        $job = { do => $do, pid => $pid, since => time, running => 1 };
    };
    my $look = sub {    # how the job is doing
        return if !$job || !$job->{running};
        my $over = waitpid($job->{pid}, POSIX::WNOHANG()) == $job->{pid};
        my $code = $?;
        my @l = grep { /\S/ } split /\r?\n/, chars(eval { slurp($log) } // '');
        my @s = grep { /^> |^Uploading|^Quit the Claude app/ } @l;
        $job->{waiting} = @s && $s[-1] =~ /^Quit/ ? 1 : 0;
        ($job->{stage} = $s[-1] // '') =~ s/^> //;
        $job->{secs} = time - $job->{since};
        return if !$over;
        $job->{running} = $job->{waiting} = 0;
        $job->{code} = $code ? 1 : 0;
        ($info) = map { /^= (.*)/ ? eval { from_json(bytes($1)) } : () } @l if $job->{do} =~ /check|unlock/;
        my $all = join "\n", @l;
        $job->{error} = $all =~ /^STOPPED: (.*)/ms ? $1 : 'It stopped unexpectedly. Details are in ' . shown($log) if $code;
        $job->{lines} = [grep { /^(?:Received|Sent|  )/ && !/nothing new|nothing yet/ } @l];
        unlink $log if !$code;
        if ($job->{do} !~ /check|unlock/ && !$job->{cancelled}) { $job->{after} = 1 }
    };
    my $state = sub {
        $look->();
        if ($job && !$job->{running} && delete $job->{after}) {    # refresh what the window knows, but keep showing the result
            my $shown = $job;
            $start->('check');
            $job->{instead_of} = $shown;
        }
        if ($job && !$job->{running} && delete $job->{redo}) { my $keep = $job->{instead_of}; $start->('check'); $job->{instead_of} = $keep if $keep }
        my $j = $job;
        if ($j && $j->{instead_of}) { $j->{running} ? ($j = { %{ $j->{instead_of} }, running => 1, stage => 'Finishing...', waiting => 0 }) : ($j = $job = $j->{instead_of}) }
        return { version => $VERSION, os => $OS, name => $name, info => $info, job => $j ? { map { $_ => $j->{$_} } grep { defined $j->{$_} } qw(do running waiting stage secs code error lines cancelled) } : undef };
    };
    my %do = (
        state => sub { $state->() },
        start => sub {
            my $q = shift;
            $look->();
            return { busy => 1 } if $job && $job->{running};
            my $do = $q->{do} // '';
            return { unknown => 1 } unless $do =~ /\A(?:send|get|setup|check|unlock)\z/;
            $start->($do, !ref $q->{pass} && defined $q->{pass} && $q->{pass} !~ /[\r\n]/ ? $q->{pass} : undef);
            return { ok => 1 };
        },
        cancel => sub { $look->(); if ($job && $job->{running} && $job->{waiting}) { kill 'TERM', $job->{pid}; $job->{cancelled} = 1 } return { ok => 1 } },
        'close-claude' => sub { $look->(); system('osascript', '-e', 'quit app "Claude"') if $REAL && $OS eq 'macos' && $job && $job->{waiting}; return { ok => 1 } },
        look => sub { return look_in(shift->{path}) },
        folders => sub {
            my $q = shift;
            $look->();
            my $busy = $job && $job->{running};
            return { error => 'Wait until the sync has finished.' } if $busy && ($job->{do} !~ /check|unlock/);
            return { error => 'Set up sync first.' } if !-f $CONF;
            my $why = eval { change_folders($q) || '' } // "That couldn't be saved.";
            return { error => $why } if $why ne '';
            if ($busy) { $job->{redo} = 1 } else { $start->('check') }
            return { ok => 1 };
        },
        quit => sub { $look->(); $quit = 1 unless $job && $job->{running}; return { ok => 1 } },
    );
    my $answer = sub {
        my ($head, $body) = @_;
        my $say = sub { my ($code, $type, $x, @h) = @_; return join "\r\n", "HTTP/1.1 $code", "Content-Type: $type", 'Content-Length: ' . length $x, 'Connection: close', 'Cache-Control: no-store', 'X-Content-Type-Options: nosniff', 'Referrer-Policy: no-referrer', @h, '', $x };
        my ($how, $path) = $head =~ m{\A(GET|POST) (\S+) HTTP/1\.[01]\r\n} or return $say->('400 Bad Request', 'text/plain', '');
        my %h = map { /\A([\w-]+):[ \t]*(.*?)[ \t]*\z/ ? (lc $1 => $2) : () } split /\r\n/, $head;
        return $say->('403 Forbidden', 'text/plain', '') if ($h{host} // '') ne "127.0.0.1:$port" || defined $h{origin} && $h{origin} ne "http://127.0.0.1:$port";
        if ($how eq 'GET') {
            return $say->('404 Not Found', 'text/plain', '') if $path ne '/';
            my $nonce = random_hex(16);
            (my $p = page_part('page')) =~ s/NONCE/$nonce/g;
            return $say->('200 OK', 'text/html; charset=utf-8', $p, "Content-Security-Policy: default-src 'none'; style-src 'nonce-$nonce'; script-src 'nonce-$nonce'; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'");
        }
        return $say->('403 Forbidden', 'text/plain', '') unless same_bytes($h{'x-token'} // '', $token);
        my $f = $path =~ m{\A/api/([\w-]+)\z} && $do{$1} or return $say->('404 Not Found', 'text/plain', '');
        my $q = eval { from_json($body) };
        $idle = 0;
        return $say->('200 OK', 'application/json', to_json($f->(ref $q eq 'HASH' ? $q : {})));
    };

    $start->('check');
    open_page("http://127.0.0.1:$port/#$token");
    my $sel = IO::Select->new($srv);
    my %in;
    while (!$quit) {
        my $t = time;
        for my $s ($sel->can_read(2)) {
            if ($s == $srv) { my $n = $srv->accept or next; $n->blocking(0); $sel->add($n); $in{$n} = ''; next }
            my $got = sysread $s, my $x, 65536;
            next if !defined $got && $!{EAGAIN};
            $in{$s} .= $x if $got;
            my $done = !$got || length $in{$s} > 65536;
            if (!$done && $in{$s} =~ /\A(.*?\r\n)\r\n(.*)\z/s) {
                my ($head, $body) = ($1, $2);
                my $want = $head =~ /^Content-Length:\s*(\d{1,6})\s*$/mi ? $1 : 0;
                if (length $body >= $want) {
                    $s->blocking(1);
                    my $out = $answer->($head, substr $body, 0, $want);
                    while (length $out) { my $n = syswrite $s, $out or last; substr($out, 0, $n) = '' }
                    $done = 1;
                }
            }
            if ($done) { $sel->remove($s); delete $in{$s}; close $s }
        }
        $look->();
        my $passed = time - $t;
        $idle += $passed > 5 ? 5 : $passed;
        last if $idle > 900 && !($job && $job->{running});    # the page was closed a while ago
    }
    my $w = eval { from_json(slurp($UI)) };
    unlink $UI if $w && $w->{token} eq $token;
}

sub run_app {    # put an icon on this computer and open it
    umask 077;
    make_path($WORK);
    write_launcher('sync-sessions', 'sync --wait');
    my $icon = make_icon();
    say_("SessionFerry is ready. Its icon:  ", shown($icon));
    return if !$REAL || $opt{'no-open'};
    # Opened the way a double-click does, so it doesn't belong to this terminal or to Claude.
    if ($OS eq 'windows') { chomp(my $n = `cygpath -w '$icon'`); local $ENV{MSYS2_ARG_CONV_EXCL} = '*'; system('explorer.exe', $n) }
    elsif ($OS eq 'macos') { system('open', $icon) == 0 or stop("Couldn't open $icon") }
    else { my $pid = fork; if (defined $pid && !$pid) { POSIX::setsid(); open STDIN, '<', '/dev/null'; open STDOUT, '>', '/dev/null'; open STDERR, '>', '/dev/null'; exec $^X, "$WORK/sessionferry.pl", 'window' or POSIX::_exit(1) } }
}

sub make_icon {
    require MIME::Base64;
    my $png = MIME::Base64::decode(page_part('icon'));
    my $desk = "$HOME/Desktop";
    if ($OS eq 'windows') {
        if ($REAL) { my $d = `powershell.exe -NoProfile -NonInteractive -Command "[Console]::OutputEncoding = [Text.Encoding]::UTF8; [Environment]::GetFolderPath('Desktop')"` // ''; $d =~ s/\s+\z//; $desk = phys($d) if $d ne '' }
        spew("$WORK/sessionferry.ico", pack('v3 C4 v2 V2', 0, 1, 1, 0, 0, 0, 0, 1, 32, length $png, 22) . $png);
        (my $here = $WORK) =~ s{^([A-Za-z]):}{/\l$1};
        $here =~ s/'/'\\''/g;
        spew("$WORK/window.sh", "perl '$here/sessionferry.pl' window\n");
        chomp(my $git = `cygpath -w / 2>/dev/null` // '');
        $git =~ s{\\$}{};
        my $win = sub { my $p = canon(chars(shift), 1); $p =~ s/'/''/g; return "'$p'" };
        my $hide = -f '/git-bash.exe';
        my $ps = "\$s = (New-Object -ComObject WScript.Shell).CreateShortcut(" . $win->("$desk/SessionFerry.lnk") . ")\n"
            . '$s.TargetPath = ' . $win->($hide ? "$git\\git-bash.exe" : "$git\\usr\\bin\\bash.exe") . "\n"
            . '$s.Arguments = ' . ($hide ? "'--hide --no-cd " : "'--login ") . '"' . ("$here/window.sh" =~ s/'/''/gr) . "\"'\n"
            . '$s.WorkingDirectory = ' . $win->($HOME) . "\n\$s.WindowStyle = 7\n\$s.Description = 'Sync Claude Code between your computers'\n"
            . '$s.IconLocation = ' . $win->("$WORK/sessionferry.ico") . "\n\$s.Save()\n";
        return "$desk/SessionFerry.lnk" if !$REAL;
        spew("$WORK/icon.ps1", "\xEF\xBB\xBF" . encode('UTF-8', $ps));
        chomp(my $f = `cygpath -w '$WORK/icon.ps1'`);
        system('powershell.exe', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $f) == 0 && -f "$desk/SessionFerry.lnk" or stop("Couldn't put the icon on the Desktop.");
        unlink "$WORK/icon.ps1";
        return "$desk/SessionFerry.lnk";
    }
    (my $here = $WORK) =~ s/'/'\\''/g;
    if ($OS eq 'macos') {
        my $app = "$desk/SessionFerry.app";
        eval { make_path("$app/Contents/MacOS", "$app/Contents/Resources"); 1 } or stop("Couldn't write to the Desktop. Allow it when macOS asks, then run this again.");
        spew("$app/Contents/Resources/icon.icns", pack('a4 N a4 N', 'icns', 16 + length $png, 'ic08', 8 + length $png) . $png);
        spew("$app/Contents/Info.plist", qq{<?xml version="1.0" encoding="UTF-8"?>\n<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n<plist version="1.0"><dict>\n}
            . join('', map { "<key>$_->[0]</key><string>$_->[1]</string>\n" } [CFBundleExecutable => 'SessionFerry'], [CFBundleIdentifier => 'ai.superqa.sessionferry'], [CFBundleName => 'SessionFerry'], [CFBundlePackageType => 'APPL'], [CFBundleIconFile => 'icon'], [CFBundleShortVersionString => $VERSION])
            . "<key>LSUIElement</key><true/>\n</dict></plist>\n");
        # Finder starts programs with a short PATH, without Homebrew's gh. The window runs on after this ends, so the icon works again next time.
        spew("$app/Contents/MacOS/SessionFerry", "#!/bin/bash\nexport PATH=\"/opt/homebrew/bin:/usr/local/bin:\$HOME/.local/bin:\$PATH\"\nnohup /usr/bin/perl '$here/sessionferry.pl' window >/dev/null 2>&1 &\n");
        chmod 0755, "$app/Contents/MacOS/SessionFerry";
        return $app;
    }
    my $menu = ($ENV{XDG_DATA_HOME} || "$HOME/.local/share") . '/applications';
    make_path($menu);
    spew("$WORK/icon.png", $png);
    (my $x = "$WORK/sessionferry.pl") =~ s/(["`\$\\])/\\$1/g;
    spew("$menu/sessionferry.desktop", "[Desktop Entry]\nType=Application\nName=SessionFerry\nComment=Sync Claude Code between your computers\nExec=perl \"$x\" window\nIcon=$WORK/icon.png\nTerminal=false\nCategories=Utility;\n");
    chmod 0755, "$menu/sessionferry.desktop";
    if (-d $desk) { copy("$menu/sessionferry.desktop", "$desk/sessionferry.desktop"); chmod 0755, "$desk/sessionferry.desktop" }
    return -d $desk ? "$desk/sessionferry.desktop" : "$menu/sessionferry.desktop";
}

# ---------------------------------------------------------------- main
my %run = (scan => sub { show_inventory(inventory()) }, export => \&run_export, plan => \&run_plan, finish => \&run_finish,
    'sync-setup' => \&run_sync_setup, sync => \&run_sync, push => \&run_push, pull => \&run_pull,
    app => \&run_app, window => \&run_window, check => \&run_check,
    version => sub { say_("sessionferry $VERSION") });
if (my $r = $run{$cmd}) { eval { $r->(); 1 } or stop($@) }
else { say_("Usage: sessionferry.pl scan | export | plan | finish | app | push | pull | sync-setup | sync   (see README.md)"); exit($cmd eq 'help' ? 0 : 2) }

__DATA__
@@ page
<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>SessionFerry</title>
<style nonce="NONCE">
:root { color-scheme: light dark; --bg: #f4f4f1; --card: #fff; --ink: #1b1b19; --soft: #5f5f5a; --line: #0002; --main: #0f6e56; --on: #fff; --bad: #a32d2d; --good: #0f6e56 }
@media (prefers-color-scheme: dark) { :root { --bg: #1c1c1a; --card: #272725; --ink: #f0f0ec; --soft: #b0b0a8; --line: #fff3; --main: #5dcaa5; --on: #04342c; --bad: #f09595; --good: #5dcaa5 } }
* { box-sizing: border-box } [hidden] { display: none !important }
body { margin: 0; min-height: 100vh; display: grid; place-items: center; background: var(--bg); color: var(--ink); font: 16px/1.5 system-ui, sans-serif; padding: 16px }
main { width: 100%; max-width: 420px; background: var(--card); border: 1px solid var(--line); border-radius: 16px; padding: 24px }
h1 { font-size: 20px; margin: 0 0 2px } #card { background: var(--bg); border-radius: 12px; padding: 12px 14px; margin: 0 0 14px } .top { display: flex; align-items: center; justify-content: space-between; gap: 10px } #card h2, #card p { margin: 0 } #card ul { margin: 6px 0; color: var(--ink); max-height: 190px } #card li { display: flex; justify-content: space-between; gap: 12px } #card li span { color: var(--soft); flex: none } #card li.bad span { color: inherit }
#send, #get { text-align: left; padding: 10px 14px } #send b, #get b { display: block } #send span, #get span { display: block; font-size: 13px; font-weight: 400 } #doing { overflow-wrap: anywhere; font-weight: 600; margin: 0 0 4px } p { margin: 0 0 12px } .soft { color: var(--soft); font-size: 14px } .bad { color: var(--bad) }
button { font: inherit; width: 100%; min-height: 52px; margin: 0 0 10px; border-radius: 10px; border: 1px solid var(--line); background: transparent; color: var(--ink); cursor: pointer }
button.main { background: var(--main); color: var(--on); border-color: transparent; font-weight: 600 } button:focus-visible, input:focus-visible { outline: 3px solid var(--main); outline-offset: 2px }
label { display: block; font-size: 14px; margin: 0 0 12px } input { font: inherit; width: 100%; padding: 10px 12px; margin-top: 4px; border: 1px solid var(--line); border-radius: 10px; background: var(--bg); color: var(--ink) }
#bar { height: 6px; border-radius: 3px; background: var(--line); overflow: hidden; margin: 0 0 12px } #bar i { display: block; width: 35%; height: 100%; background: var(--main); animation: go 1.6s ease-in-out infinite alternate } @keyframes go { to { transform: translateX(186%) } }
@media (prefers-reduced-motion: reduce) { #bar i { animation: none; width: 100% } }
ul { list-style: none; margin: 0 0 12px; padding: 0; font-size: 14px; color: var(--soft); overflow-wrap: anywhere; max-height: 220px; overflow-y: auto } li { padding: 2px 0 } #title { font-weight: 600 } .good { color: var(--good) }
button.small { width: auto; min-height: 36px; padding: 4px 12px; margin: 0; font-size: 14px } button.link { border: 0; min-height: 36px; margin: 0; color: var(--main); text-decoration: underline }
h2 { font-size: 15px; margin: 16px 0 6px } .row { display: flex; gap: 10px; align-items: center; padding: 8px 0; border-top: 1px solid var(--line); font-size: 14px; overflow-wrap: anywhere } .row > :first-child { flex: none } .row .grow { flex: 1; min-width: 0 }
.row input { width: 20px; height: 20px; margin: 0; accent-color: var(--main) } label.row { margin: 0; cursor: pointer } #at { overflow-wrap: anywhere } #dirs { max-height: 260px; overflow-y: auto; margin: 0 0 12px } #dirs button { border-width: 1px 0 0; border-radius: 0; text-align: left; min-height: 40px; margin: 0; font-size: 14px; overflow-wrap: anywhere }
</style></head>
<body><main>
<h1>SessionFerry</h1><p class="soft" id="about">Keeps your Claude Code chats and code the same on all your computers.</p>
<section id="card" hidden><div class="top"><h2 id="cardname"></h2><button class="small" id="folders">Change</button></div><ul id="list"></ul><p class="soft" id="with"></p></section>
<section id="busy" hidden><p id="doing"></p><p class="soft" id="stage"></p><div id="bar"><i></i></div><p class="soft" id="time"></p>
<div id="quit" hidden><p id="how"></p><button id="close" class="main">Close Claude for me</button><button id="cancel">Cancel</button></div></section>
<section id="result" hidden><p id="title" aria-live="polite"></p><ul id="lines"></ul></section>
<form id="pass" hidden><p id="ask"></p><label>Passphrase<input type="password" id="p1" autocomplete="off"></label><label id="again">Type it again<input type="password" id="p2" autocomplete="off"></label><p class="bad" id="wrong" aria-live="polite"></p><button hidden></button></form>
<section id="setup" hidden><p>These folders and their chats will go through a <b>private</b> repository in your own GitHub account, encrypted on this computer first. Nothing is sent until you click Send.</p><button class="main" id="set">Set up with GitHub</button></section>
<section id="act" hidden><button id="send"><b>Send from this computer</b><span id="sendwhat"></span></button><button id="get"><b>Get the latest here</b><span id="getwhat"></span></button><p class="soft" id="status"></p></section>
<section id="places" hidden><button class="small" id="back">Back</button><p id="why">Choose what syncs and where it goes on this computer.</p>
<div id="new" hidden><h2>From your other computers</h2><div id="theirs"></div></div>
<h2>On this computer</h2><p class="soft">Ticked folders sync, with their chats. The others stay on this computer.</p><div id="mine"></div><p class="soft" id="bare" hidden>You've used Claude directly in your home folder. Those chats sync, but not its files. Add the project folders you want.</p>
<p class="bad" id="oops" aria-live="polite"></p><button id="add">Add a folder</button></section>
<section id="pick" hidden><h2 id="what"></h2><button class="main" id="make" hidden></button><p class="soft" id="at" aria-live="polite"></p><button class="small" id="up">Up one folder</button><div id="dirs"></div><p class="bad" id="hmm" aria-live="polite"></p><button id="use" class="main">Use this folder</button><button id="nope">Cancel</button></section>
<section id="retry" hidden><button class="main" id="again2">Try again</button></section>
</main>
<script nonce="NONCE">
const $ = id => document.getElementById(id), show = (id, on) => { $(id).hidden = !on };
let token = location.hash.slice(1); if (token) { sessionStorage.t = token; history.replaceState(null, '', '/') } else token = sessionStorage.t || '';
let info = {}, was = '', gone = 0, view = '', target = null, place = '', last = null, then = '';
const api = async (path, body) => { const r = await fetch('/api/' + path, { method: 'POST', headers: { 'X-Token': token }, body: JSON.stringify(body || {}) }); if (!r.ok) throw new Error(r.status); return r.json() };
const when = t => { const d = new Date(t), today = new Date().toDateString() === d.toDateString(); return (today ? 'today at ' : d.toLocaleDateString() + ' at ') + d.toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' }) };
const clock = s => s < 60 ? s + (s === 1 ? ' second' : ' seconds') : Math.floor(s / 60) + ' min ' + s % 60 + ' s';
const list = lines => { $('lines').replaceChildren(...lines.map(t => { const li = document.createElement('li'); li.textContent = t.replace(/^(Sent|Received)( code)?: */, (m, way, code) => (way === 'Sent' ? 'Sent ' : 'Got ') + (code ? 'code: ' : 'chats and notes: ')); if (/^\s*!/.test(t)) li.className = 'bad'; return li })) };
function draw(s) {
  if (s.info) info = s.info;
  const j = s.job, busy = j && j.running, waiting = busy && j.waiting;
  show('busy', busy); show('bar', !waiting); show('time', busy && !waiting); show('quit', waiting);
  if (busy) {
    const to = (info.where || 'your private repository').replace(/\.git$/, '');
    $('doing').textContent = waiting ? 'Claude needs to close first' : { send: 'Sending your chats and code to ' + to, get: 'Getting your chats and code from ' + to, setup: 'Setting up your private repository on GitHub', check: 'Checking what is new', unlock: 'Checking your passphrase' }[j.do];
    $('stage').textContent = waiting ? 'It keeps its list of chats in memory, so new ones only show after it restarts.' : j.stage || 'Starting…';
    $('time').textContent = clock(j.secs) + (j.do === 'send' || j.do === 'get' ? '. The first time can take several minutes.' : '');
    $('how').textContent = s.os === 'macos' ? 'Let Claude finish what it is working on first. Or quit it yourself with Cmd+Q.' : s.os === 'windows' ? 'Right-click the Claude icon near the clock and choose Quit. Closing its window is not enough. This continues by itself.' : 'Quit the Claude app completely. This continues by itself.';
    show('close', s.os === 'macos');
  }
  const done = j && !busy, failed = done && j.code !== 0, bad = failed && !j.cancelled;
  show('result', done && (bad || j.do === 'send' || j.do === 'get') && !j.cancelled);
  if (done) { $('title').textContent = bad ? 'That didn\'t work' : j.do === 'send' ? 'Sent. Now click "Get the latest here" on your other computer.' : 'You\'re up to date. Claude is opening.'; $('title').className = bad ? 'bad' : 'good'; list(bad ? [j.error] : j.lines.length ? j.lines : ['Nothing had changed.']) }
  const st = info.state, idle = !busy;
  show('retry', idle && !st); show('setup', idle && st === 'setup'); show('pass', idle && st === 'pass'); show('again', !!info.first); show('act', idle && (st === 'ready' || st === 'pass'));
  if (then && idle) { if (!failed && st === 'ready') view = then; then = '' }
  const quiet = busy && (j.do === 'check' || j.do === 'unlock');
  if (view && (!busy || quiet)) { for (const x of ['busy', 'result', 'retry', 'setup', 'pass', 'act']) show(x, false); if (view === 'places') folders() }
  show('places', view === 'places' && (!busy || quiet)); show('pick', view === 'pick' && (!busy || quiet));
  const need = (info.theirs || []).filter(t => !t.to).length;
  $('folders').textContent = need ? 'Choose' : 'Change'; $('folders').className = need ? 'small main' : 'small';
  $('ask').textContent = info.first ? 'Choose a passphrase of at least 12 characters. You type it once on each computer. It can\'t be recovered, so keep it in your password manager.' : 'Type the passphrase you chose on your other computer.';
  const o = info.others || [], fresh = o.filter(x => x.fresh);
  show('get', !info.first); $('get').className = fresh.length || st === 'pass' && !info.first ? 'main' : ''; $('send').className = $('get').className ? '' : 'main';
  $('status').textContent = [info.sent ? 'Last sent from this computer (' + s.name + ') ' + when(info.sent * 1000) + '.' : st === 'ready' ? 'Nothing sent from here yet.' : '', ...o.map(x => x.name + ' sent ' + when(x.at) + (x.fresh ? ': not here yet.' : ': you have it.')), st === 'ready' && !o.length ? 'No other computer has synced yet.' : ''].filter(Boolean).join(' ');
  const on = (info.mine || []).filter(m => m.on), wait = (info.theirs || []);
  $('sendwhat').textContent = 'Uploads the folders above and their chats, encrypted. Do this before you leave.';
  $('getwhat').textContent = fresh.length ? 'Brings in what ' + fresh.map(x => x.name).join(' and ') + ' sent. Claude has to close for this.' : 'Brings in what your other computers sent. Claude has to close for this.';
  $('cardname').textContent = 'Folders that sync';
  $('list').replaceChildren(...on.map(m => { const li = el('li', short(m.path)); li.append(el('span', m.chats ? m.chats + (m.chats === 1 ? ' chat' : ' chats') : '')); return li }), ...wait.map(t => { const li = el('li', t.to ? short(t.to) : t.path, t.to ? '' : 'bad'); li.append(el('span', t.to ? 'arrives from ' + t.from : 'needs a place here')); return li }));
  $('why').textContent = 'Choose what syncs and where it goes on this computer.' + (st === 'pass' && !info.first ? ' To see the folders from your other computers too, go back and type your passphrase first.' : '');
  if (!on.length && !wait.length) $('list').append(el('li', st === 'pass' && !info.first ? 'None yet. They arrive from your other computer.' : 'None yet. Click Change to add one.'));
  $('with').textContent = info.code === 0 ? 'Chats and notes only, without code.' : 'With every file in them, also uncommitted work and .env files, but not node_modules.';
  show('card', !!info.mine && (!view || busy && !quiet) && !(busy && j.do === 'check' && !on.length)); show('folders', idle && st !== 'setup');
}
const el = (tag, text, cls) => { const e = document.createElement(tag); if (text) e.textContent = text; if (cls) e.className = cls; return e };
const short = p => { const h = info.home || ''; return h && (p === h || p.startsWith(h + '/') || p.startsWith(h + '\\')) ? '~' + p.slice(h.length) : p };
const go = v => { view = v; if (last) draw(last) };
async function save(q) { $('oops').textContent = ''; let r = {}; try { r = await api('folders', q) } catch (e) { r = { error: 'That couldn\'t be saved.' } } return r.error || '' }
function folders() {
  const key = JSON.stringify([info.mine, info.theirs]); if (folders.was === key) return; folders.was = key;
  $('mine').replaceChildren(...(info.mine || []).map(m => {
    const row = el('label', '', 'row'), box = el('input'), text = el('span', '', 'grow'); box.type = 'checkbox'; box.checked = !!m.on;
    text.append(el('span', short(m.path)), el('br'), el('span', m.chats ? m.chats + (m.chats === 1 ? ' chat' : ' chats') : 'no chats yet', 'soft'));
    box.onchange = async () => { const e = await save({ op: 'switch', path: m.path, on: box.checked ? 1 : 0 }); if (e) { $('oops').textContent = e; box.checked = !box.checked } else { m.on = box.checked ? 1 : 0; folders.was = JSON.stringify([info.mine, info.theirs]) } };
    row.append(box, text); return row }));
  if (!(info.mine || []).length) $('mine').append(el('p', 'None yet.', 'soft'));
  show('new', !!(info.theirs || []).length); show('bare', !!info.bare);
  $('theirs').replaceChildren(...(info.theirs || []).map(t => {
    const row = el('div', '', 'row'), text = el('span', '', 'grow'), b = el('button', t.to ? 'Change' : 'Choose', 'small' + (t.to ? '' : ' main'));
    text.append(el('span', t.path + ' (' + t.from + ')'), el('br'), el('span', t.to ? 'Goes to ' + short(t.to) : 'Where should it go here?', t.to ? 'soft' : 'bad'));
    b.setAttribute('aria-label', b.textContent + ' where ' + t.path + ' goes'); b.onclick = () => choose(t); row.append(text, b); return row }));
}
async function choose(t) { target = t; $('what').textContent = t ? 'Where should "' + t.name + '" go?' : 'Choose a folder to sync'; const sep = info.home.includes('\\') ? '\\' : '/'; show('make', !!t); if (t) { t.fresh = info.home + sep + t.name; $('make').textContent = 'Put it in ' + short(t.fresh) } go('pick'); await look(info.home) }
async function look(p) {
  $('hmm').textContent = ''; let r; try { r = await api('look', { path: p }) } catch (e) { r = { error: 'That folder can\'t be opened.' } }
  if (r.error) return void ($('hmm').textContent = r.error);
  place = r.path; $('at').textContent = r.path || 'This computer'; show('up', r.up !== undefined); $('up').onclick = () => look(r.up); show('use', r.path !== '' && r.path !== info.home); $('use').className = target ? '' : 'main';
  $('dirs').replaceChildren(...r.dirs.map(d => { const b = el('button', d.name); b.onclick = () => look(d.path); return b })); $('dirs').scrollTop = 0;
  if (r.more) $('hmm').textContent = 'Only the first 500 folders are shown.';
}
async function picked(p) { const e = await save(target ? { op: 'place', other: target.path, path: p } : { op: 'add', path: p }); if (e) $('hmm').textContent = e; else go('places') }
$('folders').onclick = () => { if (info.state === 'pass' && $('p1').value) { then = 'places'; start('unlock') } else { if (last && last.job) last.job = null; go('places') } };
$('back').onclick = () => go(''); $('add').onclick = () => choose(null); $('nope').onclick = () => go('places'); $('use').onclick = () => picked(place); $('make').onclick = () => picked(target.fresh);
async function tick() {
  try { const s = await api('state'); gone = 0; const now = JSON.stringify(s); if (now !== was) { was = now; last = s; draw(s) } }
  catch (e) { if (++gone > 2) { for (const x of ['busy', 'pass', 'setup', 'act', 'retry', 'places', 'pick']) show(x, false); show('result', true); $('title').className = ''; $('title').textContent = 'SessionFerry has closed'; list(['Open it again from its icon.']); was = '' } }
  setTimeout(tick, 1000);
}
function stopped(why) { then = ''; $('wrong').textContent = why; $('p1').focus() }
async function start(what) {
  const body = { do: what }; $('wrong').textContent = '';
  if (info.state === 'pass' && what !== 'check') {
    const p = $('p1').value;
    if (info.first && [...p].length < 12) return stopped('Use at least 12 characters.');
    if (!p) return stopped('Type your passphrase first.')
    if (info.first && p !== $('p2').value) return stopped('Those are different. Type it again.');
    body.pass = p; $('p1').value = $('p2').value = '';
  }
  try { await api('start', body) } catch (e) {}
}
$('send').onclick = () => start('send'); $('get').onclick = () => start('get'); $('set').onclick = () => start('setup'); $('again2').onclick = () => start('check');
$('pass').onsubmit = e => { e.preventDefault(); start(info.first ? 'send' : 'get') };
$('close').onclick = () => api('close-claude').catch(() => {}); $('cancel').onclick = () => api('cancel').catch(() => {});
tick();
</script></body></html>
@@ icon
iVBORw0KGgoAAAANSUhEUgAAAQAAAAEACAYAAABccqhmAAAHfElEQVR42u3dy43jRhSF4clgEmAE
zkCB0FuvvTHABByCQnAA3EwW8tJBtJcGHMK4BbCB7sZMeyg+6nG+C/wJlMif595iUZ8+//bzJwCZ
WASAAAAQAAACAEAAAAgAAAEAIICGuDwzPjM9My/cnvkKfMDt1fUyLdfQhQDqZlh+KDc5zpDDuFxz
BFD4CX91w6OwEK4tJ4QWn/T3WPbk4kNlPC3X5kAAxzztPenRUjK4EMB2Jjc+GhfBRADrGcV8dNYe
jAQg6kMiuBDAt4d7VxcIQrjWMiwU94HgtqD0zT+7EBDOnCiAwVMfeJMGhhQBjH5w4JuMvQtg8iMD
HzL1KgD9PlDZXMDNDwRLwM0PBEvAzQ8ES8DNDwRLwLQfCN4dsM8PBL8ncMQbfn4o4DiGmgXg9V7g
+NeGqxSAoR/Q2FBQ3w8EzwOc7AOCTxDuIQBf8gHKfVmoqAAufgSgKJeSAvABT6Ast1ICMPgDGh8I
2vMHgt8N8K4/EHxWQO8PBM8CTP6B4B0BT38gOAU47QcEnxY0/AOCh4G2/oDgLUHDPyB4GOjQDxB8
SMj0HwjeDTD9B4J3Axz8AYIPCPneH9An854C0P8DHc4BflQAFhRoj10EYP8f6PR9AANAIHgQ6P1/
IPhcgB0AHMKXv/60Dg3sBBAADuFef//7z9effv/VejQuAFuAeEgAL/XLH1drUulWoC1AHC6Ae2kJ
6twKJACcIgAtAQEgXABaAgIAAWgJCADpAtASEADCBaAlIAAQgJaAAJAuAC0BASBcAFoCAgABaAkI
AOkC0BIQAMIFoCUgABCAloAAkC4ALQEBIFwAWgICAAFoCQgA6QLQEhAAwgWgJSAAEICWgACQLgAt
AQEgXABaAgIAAWgJCADpAtASEADCBaAlIAAQQHpLQAA1X5hKS0AABKC0BARAAEpLQAAEoLQEBEAA
SktAAASgtAQEQABKS0AABKC0BARAAEpLQAAEoLQEBEAASktAAASgCIAACEBpAQiAAJQhIAEQgLIN
SAAEoFIiPwEQgAqO/ARAACo48hMAAajgyE8ABKCCIz8BEIAKjvwEQAAqOPITAIg2OPITAAggOPIT
AAggOPITAAjAn4MSAEIF4O/BCQCBAhD5CQChAhD5CQChAhD5CQCBAhD5CQChAhD5CQChAhD5CQCB
AhD5CQChAhD5CQChAhD5CSCaFp9+Ij8BYCP3i/9+E9wrTQAiPwFEc4+9rytJACI/AcRH/veVIACR
nwBE/iXypwlA5CcAkf+D6lkAIj8BiPz/Uz0KQOQnAJH/O5G/dwGI/AQg8q+ongQg8hOAyL+yehCA
yE8AIv8PRv7eBCDyE4DIv6FaFoDITwAi/8ZqUQAiPwGI/A9G/tYFIPITgMi/Y1lTEEBQ5CcAEEBw
5CcAEEBw5CcAEEBw5CcAEEBw5CcAEEBw5CcAEEBw5CcAEEBw5CcAEEBw5CcAEEBw5CcAEEBw5CcA
EEBw5CcAEEBw5CcAEEBw5FdESwDBkV8RAAEER35FAAQg8isCIACRXxEAAYj8igAIQORXBEAAIr8i
AAIQ+RUBEIDIrwiAAER+RQAEQACKALQAWgBFAIaAhoCKAGwDagkUAXgRSEugCMCrwEoRgMNAShGA
48BKEYAPgigCIACfBFMEQAA+CqoIgAB8FtyFCQLwxyAEAALw12AEAALQEhAACEBLQAAgAC0BAYAA
tAQEAALQEhAACEBLQAAgAC0BAYAAtAQEAALQEhAACEBLQAAgAC0BAYAAtAQEAALQEhAACEBLQAAg
AC0BAYAAtAQEAALQElgzEEByS2C9QADBLYF1AgEEtwTWCAQQ3BJYHxBAcEtgXVBKADeLWL4lsCZ4
gNseApgtZPmWwHrgAWYC6KQlsA4oJYDJQgJNMu0hgNFCAk0y7iGAi4UEmuSyhwBsBQIdbgGuEYCt
QKCzLcA1ArATAHS2A7BGAAaBQGcDwDUCGCwo0BTDngIwBwA66//XCuBqYYEmuB4hAO8DAJ3s/z8i
gDtPFheomqc19/RaATgXADT+/v8WAdgNADqY/j8qALsBQAfT/y0CMAwEGh/+bRGAFAB08PTfIgDD
QKDh4d9WAdgSBBrd+ttLAA4IAQ0d/NlbAGYBQKO9/14CsCMANDb531MADgkBDRz6OVIAg4EgUGTw
N9QgAANBoKHB3xEC8N1A4Dzmve7bPQXg3QCg4j3/MwTgtCBQ0Wm/swVgHgBU3vcfLQBnBYBK3vUv
JQBDQaDCod+ZAiABoOKb/wwBkABQ6c1/lgBIAKjw5j9TACQAVHbzny0AuwNAoWl/LQLwngBw4j5/
jQJwghA44GRfSwIwFwBO7vdrFMBLSyANIPGpP5a+/2oQwEtL4MtCSPqSz1DDvVeLAF5/Y9CHRtEr
t88bv+HXuwC0BRD3CeDNewMSAVp+4k8132O1C0BrAFGfAN4MCyftASqN+VMtw71eBfA+FVwlAxR+
0l9bedr3JoD3yWBcXqogBBx5w8/LtTb0cO/0IoDvJYRxiWUzOWDlTT4v187Y8hM+WQAACAAAAQAg
AAAEAIAAAAIAQAAA0vgPFDWI+Xtk9RMAAAAASUVORK5CYII=
