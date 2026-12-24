# SessionFerry

**Your Claude Code sessions, on every computer you use.** Windows, macOS and Linux. Encrypted sync. Free and open source.

A Claude Code plugin that moves your sessions to another computer, or keeps them in sync between your computers, with their full history: Windows, macOS or Linux, in any direction.

Got a new laptop? Copying `~/.claude` isn't enough. The desktop app keeps a separate record for each session, and everything is tied to your old folder paths, so the sidebar stays empty. This plugin moves both parts and converts the paths.

> **Unofficial.** Not made or supported by Anthropic. It relies on how Claude stores sessions today, which isn't documented and could change in any update. Moving only adds sessions and never replaces existing ones, but keep your old computer until you've checked the new one.

## Install

On both computers, in Claude Code:

```
/plugin marketplace add SuperQA-ai/sessionferry
/plugin install sessionferry@sessionferry
```

There's nothing else to install. It uses Perl and `tar` (and `git` and `openssl` for sync), which come with macOS, most Linux systems and [Git for Windows](https://git-scm.com/downloads/win). On a new Mac, Git may first ask to install Apple's command line tools.

## Move your sessions

**On the old computer**, run:

```
/sessionferry:export
```

You get one `sessionferry-….tar.gz` file in the `sessionferry-files` folder in your home folder. Copy it to the new computer.

By default it holds only your sessions, and the export lists code that isn't saved anywhere else (uncommitted, unpushed or not in git). To pack your project folders too:

```
/sessionferry:export --with-code
```

**On the new computer**:

1. Install the Claude app, sign in with the same account, and open the Code tab once.
2. Run `/sessionferry:import` and check where each project will go.
3. Quit the Claude app and double-click the `finish-import` file it made. On Linux, run it in a terminal.
4. Open the app. Your sessions are in the Code tab, and in `claude --resume`.

When you continue an old session on a different system, tell Claude, for example, "I'm on a Mac now, the repo is at ~/repo". The old conversation still mentions the old paths.

## Keep two computers in sync

Moving is for a new laptop. If you keep using both computers, sync them through a private GitHub repository in your own account. There's no extra app to install and no server of ours.

**Set it up once on each computer:** sign in to GitHub with [`gh auth login`](https://cli.github.com), then run `/sessionferry:sync`. The first computer makes a private repository called `sessionferry-data`; the others find it. You also get a `sync-sessions` file in the `sessionferry-files` folder in your home folder.

**Then, whenever you switch computers:**

1. Quit the Claude app and double-click `sync-sessions`. The first time, it asks for a passphrase: choose one on the first computer, type the same one on the others.
2. Do the same on the other computer, then open Claude. Your sessions are in the sidebar, up to date.

**Other places to sync through:** any private Git repository (`--repo ADDRESS`), or a folder that OneDrive, Dropbox, Google Drive or iCloud Drive keeps on all your computers (`--folder PATH`). With a folder, let the drive finish before you sync the next computer.

If you'd rather not quit Claude on the computer you're leaving, `/sessionferry:sync` sends from inside Claude. Receiving always needs the app closed, because the app keeps its session list in memory.

What to expect:

- **A session continued on one computer** continues on the other.
- **A session continued on both** is kept twice, and the second one is named after the computer it came from. No messages are dropped or mixed.
- **Titles and archiving** follow the latest change.
- **Deleting** a session on one computer doesn't delete it on the others, and it doesn't come back.
- **Memory notes** follow the newer version. If both sides changed, yours stays and the other is saved in `sessionferry-files/sync-kept`.
- **Code isn't synced.** Use git for that. Pinned sessions, sidebar groups, settings and your personal `CLAUDE.md` aren't either.
- **Projects outside your home folder** need to be told where they go: `--map 'D:\work=/Users/me/work'`.

**Encryption:** files are encrypted with AES-256 (by `openssl`) and signed with HMAC-SHA256 before they leave your computer, with keys made from your passphrase (PBKDF2, 600,000 rounds). File names give nothing away either. GitHub or your cloud provider can still see how many files there are, their sizes and when they change. Repositories that anyone can read are refused. The passphrase itself isn't stored, but the key made from it is, in your home folder. If you lose the passphrase, start again with a new repository or folder; your sessions are still on your computers. This hasn't had an independent security review.

## What moves

| Moves | Doesn't move |
|---|---|
| Full conversations, including subagents | Your code, unless you add `--with-code` |
| Desktop app sessions: title, model, dates, archived state | Your sign-in, connectors and MCP servers |
| Claude's memory notes for each project | Pinned sessions and sidebar groups |
| Your personal `CLAUDE.md`, if the new computer has none | Rewind points from before the move |
| | `settings.json`, hooks and plugins |

### With `--with-code`

- Packs every file in your project folders, uncommitted work and git history included.
- **That includes files like `.env`.** The export lists the ones that probably hold passwords or keys.
- Leaves out folders your tools recreate, such as `node_modules`, `.venv` and `__pycache__`, and symbolic links. It lists the folders and counts the links.
- Never packs your home folder or `~/.claude`, even if you've used Claude there.
- On the new computer, code only goes into a new or empty folder. It's never merged into one that already has files. Use `--no-code` to import only the sessions.
- Moving from Windows, it sets `core.autocrlf` in the copied repositories, so git doesn't show every file as changed.

## What it changes on the new computer

- Adds files under `~/.claude/projects` and in the Claude app's `claude-code-sessions` folder. Existing files are left alone.
- Sets `cleanupPeriodDays` to 3650 in `~/.claude/settings.json`. By default, Claude Code deletes conversations older than 30 days. To leave the setting alone, ask for `--no-retention`.
- Switches sessions that skipped all permission checks back to asking.
- In conversations, only the `cwd` (current folder) fields are converted. What you and Claude said is unchanged.

## Privacy

Everything runs on your computer. The plugin has no server and sends nothing anywhere: sync only puts encrypted files in the repository or folder you choose. GitHub keeps only the latest version on each branch, though it may hold on to replaced versions for a while. The export bundle **isn't encrypted** and holds your full conversations, and your code if you packed it, including any passwords or keys in them. Move it by USB drive or AirDrop, delete it afterwards, and never import a bundle from someone else.

## Without the plugin

The script works on its own:

```bash
perl plugins/sessionferry/scripts/sessionferry.pl scan
perl plugins/sessionferry/scripts/sessionferry.pl export --project /path/to/project
perl plugins/sessionferry/scripts/sessionferry.pl plan --bundle FILE --map 'C:\work\app=/Users/me/app'
perl plugins/sessionferry/scripts/sessionferry.pl sync-setup --github
perl plugins/sessionferry/scripts/sessionferry.pl sync
```

Other options: `--account ACCOUNT/ORG` (put sessions under a different account, experimental), `--no-app` (command-line sessions only), `--app-dir` and `--claude-dir` (unusual install locations).

## How well tested is it?

- The method was used for a real move of desktop app sessions from Windows to a Mac.
- The automated tests imitate all nine combinations of Windows, macOS and Linux.
- Moves **to** Windows or Linux haven't been tried with the real app yet. Reports are welcome.
- **Sync is new.** It's tested between imitated computers, including random use of three at once, but not yet between two real ones or through a real cloud drive.

Run the tests with `perl tests/move.t` and `perl tests/sync.t`, or only some of them with `perl tests/move.t "^linux"`.

## Related

[claude-code-export-import](https://github.com/Dangelo123/claude-code-export-import) is a separate Python tool with a graphical interface. It can also move pinned sessions and MCP settings. Its write-up of how the app stores sessions helped confirm the approach used here.

Other tools sync Claude Code sessions, and one of them may suit you better:

- [claude-git-sync](https://github.com/sefagurel/claude-git-sync): a menu bar app that syncs the desktop app's sessions between Macs through a private Git repository
- [reinstate](https://github.com/HarjjotSinghh/reinstate): encrypted sync of Claude Code and Codex sessions between Windows and macOS through your own storage bucket
- [claude-sync](https://github.com/tawanorg/claude-sync): encrypted sync of the `~/.claude` folder through cloud storage

## License

[MIT](LICENSE)
