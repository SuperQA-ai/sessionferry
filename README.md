<p align="center"><img src="docs/hero.png" alt="SessionFerry: Send on one computer, Get the latest on the other" width="100%"></p>

<h3 align="center">Stop on one computer. Carry on, in the same chat, on another.</h3>

<p align="center">Windows, macOS and Linux &nbsp;·&nbsp; Encrypted &nbsp;·&nbsp; Free and open source &nbsp;·&nbsp; Unofficial</p>

<p align="center"><a href="https://superqa-ai.github.io/sessionferry/"><b>Website and demo</b></a></p>

Claude Code keeps your chats on one computer. Copying `~/.claude` to another isn't enough: the desktop app keeps a separate record of every session, and everything is tied to your old folder paths, so the sidebar stays empty.

SessionFerry brings over the chats **and** the code they belong to, and fixes the paths.

## How it works

1. Click **Send from this computer** before you leave.
2. Click **Get the latest here** on the other one.
3. Open Claude. Your chats are in the sidebar and your code is where you left it.

It all goes through a private GitHub repository in **your own** account, encrypted before it leaves your computer. We have no server and never see your data.

## What comes along

| | |
|---|---|
| **Your chats** | Full history, with their titles and place in the app's sidebar |
| **Your code** | Uncommitted work, Git history and branches, and files like `.env` |
| **What Claude knows** | Memory notes, your `CLAUDE.md`, commands, agents and skills |

If you changed the same chat on both computers, both versions are kept. If you changed the same file, the latest edit is used and the other one is saved.

## Get started

On each computer, in Claude Code:

```
/plugin marketplace add SuperQA-ai/sessionferry
/plugin install sessionferry@sessionferry
/sessionferry:open
```

That puts a **SessionFerry** icon on your Desktop and opens its window. Click **Set up with GitHub**, then choose a passphrase. Type the same one on your other computers.

You need a GitHub account and its [command line tool](https://cli.github.com), signed in with `gh auth login`. The rest comes with macOS, most Linux systems and [Git for Windows](https://git-scm.com/downloads/win).

<details>
<summary><b>Without the plugin</b></summary>

```bash
gh auth login
gh repo clone SuperQA-ai/sessionferry ~/sessionferry
perl ~/sessionferry/plugins/sessionferry/scripts/sessionferry.pl app
```

</details>

## You choose the folders

<img src="docs/folders.png" alt="The All folders list, with a tick box for each folder" width="340" align="right">

Every folder you've used Claude Code in syncs, wherever it is.

Click **All folders** to:

- untick what should stay on this computer
- add folders you haven't used Claude in
- choose where a folder goes when your computers are laid out differently, for example `D:\work` to `~/work`

<br clear="both">

## Questions

**Does every sync make a new repository?**
No. It's made once, when you set up the first computer. It's called `sessionferry-data`, it's private, and every sync and every computer uses it. Sign in to the same GitHub account on each computer.

**Can GitHub read my chats?**
No. Everything is encrypted with AES-256 first, with a key made from your passphrase. GitHub can see how many files there are, their sizes and when they change. This hasn't had an independent security review.

**What if I forget the passphrase?**
It can't be recovered. Start again with a new repository: your chats and code are still on your computers.

**Does it sync by itself?**
No. Nothing leaves your computer until you click.

**Why does Claude have to close when I get the latest?**
The app keeps its list of chats in memory, so new ones only show after it restarts. Sending works while Claude is open.

**What doesn't sync?**
Your Claude sign-in and settings, and folders your tools recreate, such as `node_modules` and `.venv`.

**I only want to move once, to a new laptop.**
Run `/sessionferry:export` on the old one and `/sessionferry:import` on the new one. [How to move](docs/guide.md#move-your-sessions)

## Good to know

SessionFerry is new, and it's **not made or supported by Anthropic**. It relies on how Claude stores sessions today, which isn't documented and could change in any update. It has synced a real Windows laptop with a real Mac. Linux has only been tested automatically so far. Keep your old computer until you've checked the new one.

**More:** [Full guide](docs/guide.md) · [Privacy](PRIVACY.md) · [Encryption](docs/guide.md#keep-two-computers-in-sync) · [How it's tested](docs/guide.md#how-well-tested-is-it) · [Report a problem](https://github.com/SuperQA-ai/sessionferry/issues)

## Similar tools

One of these may suit you better:

- [claude-code-export-import](https://github.com/Dangelo123/claude-code-export-import): a Python tool with a graphical interface that also moves pinned sessions and MCP settings. Its write-up of how the app stores sessions helped confirm the approach used here.
- [claude-git-sync](https://github.com/sefagurel/claude-git-sync): a menu bar app that syncs the desktop app's sessions between Macs through a private Git repository
- [reinstate](https://github.com/HarjjotSinghh/reinstate): encrypted sync of Claude Code and Codex sessions between Windows and macOS through your own storage bucket
- [claude-sync](https://github.com/tawanorg/claude-sync): encrypted sync of the `~/.claude` folder through cloud storage

## License

[MIT](LICENSE), by SuperQA
