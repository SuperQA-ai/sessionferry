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

our $VERSION = '0.6.4';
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
                        my $next = grep { $_ eq $h } @{ $e->{was} || [] };    # they started from our version
                        # Changed on both, or never synced before: the latest edit wins. In the same second, both computers must pick the same one.
                        my $newer = $next || $e->{t} > $s[9] || $e->{t} == $s[9] && $e->{h} gt $h;
                        my $copy = "$WORK/sync-kept/" . strftime('%Y%m%d-%H%M%S', localtime) . '/' . bytes($k);
                        make_path(dirname($copy));
                        spew($copy, $newer ? $mine : $d);
                        if ($newer) { put_text($p, $d, $e->{t}, \@s); remember_version($st, $k, (grep { /\A[0-9a-f]{64}\z/ } @{ $e->{was} || [] }), $h, $e->{h}); $n{notes}++ }
                        else { remember_version($st, $k, $e->{h}, $h) }
                        push @both, "$k was changed on both computers. The latest edit was used" . ($newer ? ", from $ix->{name}; yours is saved as " : "; the one from $ix->{name} is saved as ") . shown($copy) if !$next;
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
    my $how = $opt{progress} ? 'Choose one under All folders.' : 'Set one with --map.';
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
    return $out->({ state => 'setup' }) if !-f $CONF;
    my $c = load_sync();
    if (!-f $KEYFILE && !$opt{unlock}) {
        my $v = $REPO ? repo_fetch() : -f phys(bytes($c->{folder})) . '/sessionferry-sync/vault.json';
        return $out->({ state => 'pass', first => $v ? 0 : 1 });
    }
    open_vault($c);
    my $st = -f $STATE ? eval { from_json(slurp($STATE)) } || {} : {};
    my @from = others($c);
    $out->({ state => 'ready', sent => $st->{index} ? 1 : 0, others => [map { { name => $_->{name}, at => $_->{created}, fresh => ($st->{got}{ $_->{id} } // '') eq $_->{created} ? 0 : 1 } } @from], %{ folder_list($c, $st, @from) } });
}

sub listed_folders {    # also those left out, even inside a folder that syncs
    my $inv = shift;
    my $win = $OS eq 'windows';
    my ($in, $not) = do { local $opt{leave} = []; code_roots($inv) };
    push @$in, grep { my $l = $_; -d phys(bytes($l)) && !grep { key($l, $win) eq key($_, $win) } @$in } @{ $opt{leave} };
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
        my @go = $edge ? ($edge, "--app=$url", '--window-size=500,640', '--no-first-run') : ('rundll32.exe', 'url.dll,FileProtocolHandler', $url);
        my $pid = fork // return;
        if (!$pid) { open STDOUT, '>', '/dev/null'; open STDERR, '>', '/dev/null'; exec @go or POSIX::_exit(1) }
    }
    else { system($OS eq 'macos' ? 'open' : 'xdg-open', $url) }
}

sub ask_window {    # talk to a window that is already open
    my ($w, $path) = @_;
    local $SIG{PIPE} = 'IGNORE';    # on a Mac, a window that is long gone can still seem to accept the connection
    my $s = IO::Socket::INET->new(PeerAddr => '127.0.0.1', PeerPort => $w->{port}, Proto => 'tcp', Timeout => 2) or return;
    return if !$s->connected;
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
        if ($s && ask_window($w, 'quit')) {    # it removes its window.json when it closes, which must not hit the new one
            for (1 .. 50) { last if !-f $UI; select undef, undef, undef, 0.1 }
        }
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
        unlink "$WORK/sessionferry.ico";    # Windows keeps showing the old picture for a name it knows
        spew("$WORK/icon.ico", pack('v3 C4 v2 V2', 0, 1, 1, 0, 0, 0, 0, 1, 32, length $png, 22) . $png);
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
            . '$s.IconLocation = ' . $win->("$WORK/icon.ico") . "\n\$s.Save()\n";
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
        utime undef, undef, $app;    # so Finder looks at the picture again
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
:root { color-scheme: light dark; --bg: #f5f5f9; --card: #fff; --ink: #0d0e1c; --soft: #5a5b78; --line: #0d0e1c22; --main: #e0064b; --link: #e0064b; --on: #fff; --bad: #96500a; --good: #0b7a4b }
@media (prefers-color-scheme: dark) { :root { --bg: #0c0c14; --card: #13141f; --ink: #f2f2f7; --soft: #a9a9bf; --line: #fff3; --main: #e0064b; --link: #ff4d88; --on: #fff; --bad: #f0b060; --good: #4fd39a } }
* { box-sizing: border-box } [hidden] { display: none !important }
body { margin: 0; min-height: 100vh; display: grid; place-items: center; background: var(--bg); color: var(--ink); font: 16px/1.5 system-ui, sans-serif; padding: 16px }
main { width: 100%; max-width: 420px; background: var(--card); border: 1px solid var(--line); border-radius: 16px; padding: 24px }
h1 { font-size: 20px; margin: 0 0 2px } p { margin: 0 0 12px } .soft { color: var(--soft); font-size: 14px } .bad { color: var(--bad) }
button { font: inherit; width: 100%; min-height: 52px; margin: 0 0 10px; border-radius: 10px; border: 1px solid var(--line); background: transparent; color: var(--ink); cursor: pointer }
button.main { background: var(--main); color: var(--on); border-color: transparent; font-weight: 600 } button:focus-visible, input:focus-visible { outline: 3px solid var(--link); outline-offset: 2px }
label { display: block; font-size: 14px; margin: 0 0 12px } input { font: inherit; width: 100%; padding: 10px 12px; margin-top: 4px; border: 1px solid var(--line); border-radius: 10px; background: var(--bg); color: var(--ink) }
#bar { height: 6px; border-radius: 3px; background: var(--line); overflow: hidden; margin: 0 0 12px } #bar i { display: block; width: 35%; height: 100%; background: var(--main); animation: go 1.6s ease-in-out infinite alternate } @keyframes go { to { transform: translateX(186%) } }
@media (prefers-reduced-motion: reduce) { #bar i { animation: none; width: 100% } }
ul { list-style: none; margin: 0 0 12px; padding: 0; font-size: 14px; color: var(--soft); overflow-wrap: anywhere; max-height: 220px; overflow-y: auto } li { padding: 2px 0 } #title { font-weight: 600 } .good { color: var(--good) }
button.small { width: auto; min-height: 36px; padding: 4px 12px; margin: 0; font-size: 14px } button.link { border: 0; min-height: 32px; margin: 0; font-size: 13px; color: var(--link); text-decoration: underline } .row button.link { width: auto; padding: 0 } .path { display: block; font-size: 13px; color: var(--soft); white-space: nowrap; overflow: hidden; text-overflow: ellipsis } .path.bad { color: var(--bad); white-space: normal }
h2 { font-size: 15px; margin: 16px 0 6px } .row { display: flex; gap: 10px; align-items: center; padding: 8px 0; border-top: 1px solid var(--line); font-size: 14px; overflow-wrap: anywhere } .row > :first-child { flex: none } .row .grow { flex: 1; min-width: 0 }
.row input { width: 20px; height: 20px; margin: 0; accent-color: var(--main) } label.row { margin: 0; cursor: pointer } #at { overflow-wrap: anywhere } #dirs { max-height: 260px; overflow-y: auto; margin: 0 0 12px } #dirs button { border-width: 1px 0 0; border-radius: 0; text-align: left; min-height: 40px; margin: 0; font-size: 14px; overflow-wrap: anywhere }
</style></head>
<body><main>
<h1>SessionFerry</h1><p class="soft" id="where"></p>
<section id="busy" hidden><p id="stage"></p><div id="bar"><i></i></div><p class="soft" id="time"></p>
<div id="quit" hidden><p id="how"></p><button id="close" class="main">Close Claude for me</button><button id="cancel">Cancel</button></div></section>
<section id="result" hidden><p id="title" aria-live="polite"></p><ul id="lines"></ul></section>
<form id="pass" hidden><p id="ask"></p><label>Passphrase<input type="password" id="p1" autocomplete="off"></label><label id="again">Type it again<input type="password" id="p2" autocomplete="off"></label><p class="bad" id="wrong" aria-live="polite"></p><button hidden></button></form>
<section id="setup" hidden><p>Your chats, project folders and Claude's notes go to a <b>private</b> repository in your own GitHub account. Files like <b>.env</b> are included. Everything is encrypted on this computer first.</p><button class="main" id="set">Set up with GitHub</button></section>
<section id="act" hidden><p class="soft" id="news"></p><button id="send">Send from this computer</button><button id="get">Get the latest here</button><button class="link" id="folders">All folders</button></section>
<section id="places" hidden><button class="small" id="back">Back</button>
<h2>All folders</h2><p class="soft">Ticked folders sync, with their chats.</p><div id="theirs"></div><div id="mine"></div><p class="soft" id="bare" hidden>You've used Claude directly in your home folder. Those chats sync, but not its files. Add the project folders you want.</p>
<p class="bad" id="oops" aria-live="polite"></p><button class="link" id="add">Add a folder</button></section>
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
  $('where').textContent = 'This computer: ' + s.name;
  const j = s.job, busy = j && j.running, waiting = busy && j.waiting;
  show('busy', busy); show('bar', !waiting); show('time', busy && !waiting); show('quit', waiting);
  if (busy) {
    $('stage').textContent = waiting ? 'Claude needs to close first' : j.stage || { send: 'Starting…', get: 'Starting…', setup: 'Talking to GitHub…', check: 'Checking…', unlock: 'Checking…' }[j.do];
    $('time').textContent = clock(j.secs) + (j.do === 'send' || j.do === 'get' ? '. The first time can take several minutes.' : '');
    $('how').textContent = s.os === 'macos' ? 'Let Claude finish what it is working on first. Or quit it yourself with Cmd+Q.' : s.os === 'windows' ? 'Right-click the Claude icon near the clock and choose Quit. Closing its window is not enough. This continues by itself.' : 'Quit the Claude app completely. This continues by itself.';
    show('close', s.os === 'macos');
  }
  const done = j && !busy, failed = done && j.code !== 0, bad = failed && !j.cancelled;
  show('result', done && (bad || j.do === 'send' || j.do === 'get') && !j.cancelled);
  if (done) { $('title').textContent = bad ? 'That didn\'t work' : j.do === 'send' ? 'Sent. You can switch computers now.' : 'You\'re up to date. Claude is opening.'; $('title').className = bad ? 'bad' : 'good'; list(bad ? [j.error] : j.lines.length ? j.lines : ['Nothing had changed.']) }
  const st = info.state, idle = !busy;
  show('retry', idle && !st); show('setup', idle && st === 'setup'); show('pass', idle && st === 'pass'); show('again', !!info.first); show('act', idle && (st === 'ready' || st === 'pass'));
  if (then && idle) { if (!failed && st === 'ready') view = then; then = '' }
  const quiet = busy && (j.do === 'check' || j.do === 'unlock');
  if (view && (!busy || quiet)) { for (const x of ['busy', 'result', 'retry', 'setup', 'pass', 'act']) show(x, false); if (view === 'places') folders() }
  show('places', view === 'places' && (!busy || quiet)); show('pick', view === 'pick' && (!busy || quiet));
  const need = (info.theirs || []).filter(t => !t.to).length;
  $('folders').textContent = 'All folders' + (need ? ' (' + need + (need > 1 ? ' need' : ' needs') + ' a place)' : '');
  $('ask').textContent = info.first ? 'Choose a passphrase of at least 12 characters. You type it once on each computer. It can\'t be recovered, so keep it in your password manager.' : 'Type the passphrase you chose on your other computer.';
  const o = info.others || [], fresh = o.filter(x => x.fresh);
  show('get', !info.first); $('get').className = fresh.length || st === 'pass' && !info.first ? 'main' : ''; $('send').className = $('get').className ? '' : 'main';
  $('news').textContent = o.length ? o.map(x => x.name + ' last synced ' + when(x.at) + (x.fresh ? '' : ', and you have it')).join('. ') + '.' : st === 'ready' && info.sent ? 'Now get it on your other computer.' : '';
}
const el = (tag, text, cls) => { const e = document.createElement(tag); if (text) e.textContent = text; if (cls) e.className = cls; return e };
const short = p => { const h = info.home || ''; return h && (p === h || p.startsWith(h + '/') || p.startsWith(h + '\\')) ? '~' + p.slice(h.length) : p };
const name = p => p.split(/[\\/]/).filter(Boolean).pop() || p;
const go = v => { view = v; if (last) draw(last) };
async function save(q) { $('oops').textContent = ''; let r = {}; try { r = await api('folders', q) } catch (e) { r = { error: 'That couldn\'t be saved.' } } return r.error || '' }
function folders() {
  const key = JSON.stringify([info.mine, info.theirs]); if (folders.was === key) return; folders.was = key;
  $('mine').replaceChildren(...(info.mine || []).map(m => {
    const row = el('label', '', 'row'), box = el('input'), text = el('span', '', 'grow'); box.type = 'checkbox'; box.checked = !!m.on;
    text.append(el('b', name(m.path)), el('span', short(m.path), 'path')); row.title = m.path;
    box.onchange = async () => { const e = await save({ op: 'switch', path: m.path, on: box.checked ? 1 : 0 }); if (e) { $('oops').textContent = e; box.checked = !box.checked } else { m.on = box.checked ? 1 : 0; folders.was = JSON.stringify([info.mine, info.theirs]) } };
    row.append(box, text); return row }));
  if (!(info.mine || []).length) $('mine').append(el('p', 'None yet.', 'soft'));
  show('bare', !!info.bare);
  $('theirs').replaceChildren(...(info.theirs || []).map(t => {
    const row = el('div', '', 'row'), text = el('span', '', 'grow'), b = el('button', t.to ? 'Change' : 'Choose', t.to ? 'link' : 'small main');
    text.append(el('b', t.name), el('span', t.to ? 'New from ' + t.from : 'From ' + t.from + '. Where should it go?', t.to ? 'path' : 'path bad')); row.title = t.path + (t.to ? ' → ' + t.to : '');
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
$('folders').onclick = () => { if (info.state === 'pass') { then = 'places'; start('unlock') } else { if (last && last.job) last.job = null; go('places') } };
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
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
AAZJREFUAwBKHIvcAOVWXAAAAABJRU5ErkJggg==
