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

One command sends everything, one command brings it all back: your chats, your project folders exactly as you left them, and Claude's notes. It goes through a private GitHub repository in your own account, encrypted. There's no drive app to install and no server of ours.

**Set it up once on each computer.** In Claude Code:

```
/sessionferry:open
```

Or in a terminal, without the plugin:

```bash
gh auth login
gh repo clone SuperQA-ai/sessionferry ~/sessionferry
perl ~/sessionferry/plugins/sessionferry/scripts/sessionferry.pl app
```

That puts a **SessionFerry** icon on your Desktop and opens its window. Choose a passphrase on the first computer and type the same one on the others.

**From then on, there are two buttons:**

- **Send from this computer**, before you leave. Claude can stay open.
- **Get the latest here**, on the other computer. Claude has to close for this, because the app keeps its session list in memory. On a Mac there's a button for it; on Windows, right-click Claude's icon near the clock and choose Quit. The window carries on by itself and opens Claude again.

It also sends what's new on that computer, so nothing gets left behind. Nothing syncs until you click.

The window is a page that this script serves to your own computer only, and it closes itself 15 minutes after you close the page. Prefer a terminal? `perl ~/sessionferry-files/sessionferry.pl push` and `pull` do the same, and so does `/sessionferry:sync` for sending.

**What comes along**

- Full chats, their place in the app's sidebar, titles, archived state, and memory notes
- Every file in your project folders: uncommitted work, Git history and branches, **and files like `.env`**
- Your own `CLAUDE.md`, commands, agents and skills in `~/.claude`

Not `node_modules`, `.venv` and other folders your tools recreate (run `npm install` or similar once), symbolic links, or your Claude sign-in and settings. To leave your code out, run `sync-setup --github --no-code` first.

**When both computers changed something**

- **The same chat:** both versions are kept, and the second one is named after the computer it came from.
- **The same file:** the latest edit is used. The other one is saved in `sessionferry-files/sync-kept`, like every file that sync replaces or deletes.
- **Different commits in the same repository:** yours stay, and the others are there as `<computer>/<branch>`, ready to merge.
- **Deleting a chat** on one computer doesn't delete it on the others, and it doesn't come back. Deleting a file does carry over.

**Which folders:** every folder you've used Claude Code in, wherever it is. A folder in your home folder goes to the same place in the other computer's home folder. They're at the top of the window. Click **Change** there to:

- choose where a folder goes on this computer, for example `D:\work` to `~/work`, or `Documents\GitHub` to `~/code`. Folders outside your home folder wait until you choose. To choose before the first sync, type your passphrase and click **Change**.
- add folders Claude hasn't been used in
- untick folders that should stay on this computer, with their chats. What you already sent stays on the other computers.

If you use Claude directly in your home folder, those chats sync but the files don't: add the project folders you want. In a terminal, `sync-setup --map 'D:\work=/Users/me/work'` sets a place too.

**Other places to sync through:** any private Git repository (`--repo ADDRESS`), or a folder that OneDrive, Dropbox, Google Drive or iCloud Drive keeps on all your computers (`--folder PATH`). With a folder, let the drive finish before you sync the next computer.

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
perl plugins/sessionferry/scripts/sessionferry.pl push
perl plugins/sessionferry/scripts/sessionferry.pl pull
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
