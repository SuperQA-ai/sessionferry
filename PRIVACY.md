# Privacy

SessionFerry runs on your computer. SuperQA has no server for it, and never receives your chats, your code or any other information about you. It has no analytics, tracking or ads.

## What it reads

When you use it, SessionFerry reads your own Claude Code chats, the desktop app's session records, Claude's memory notes, your `CLAUDE.md`, commands, agents and skills, and the project folders you sync. These can contain personal data, passwords and keys, for example in `.env` files.

It doesn't read your Claude sign-in, and it never asks for your GitHub password.

## Where your data goes

**Sync.** Nothing is sent until you click Send or Get, or run a sync command. Your data then goes to one place that you chose: a private repository in your own GitHub account, another private Git repository, or a folder on your own cloud drive. It's encrypted on your computer first, including file names and your computer's name.

The service you chose can still see some things: which account made the repository, how many encrypted files there are, their sizes, when they change, and a random ID for each of your computers. GitHub handles that under [its own privacy statement](https://docs.github.com/en/site-policy/privacy-policies/github-general-privacy-statement). SessionFerry contacts GitHub through `git` and GitHub's own `gh` tool, with your existing sign-in. Opening the window also checks your repository for new data.

**Export.** `/sessionferry:export` makes a file on your computer and sends it nowhere. That file is **not encrypted**, so keep it private and delete it when you've finished.

**Claude.** When you use a `/sessionferry:` command, Claude runs the script and sees what it prints, such as folder paths and how many chats you have. Anthropic handles that like the rest of your conversation. The window and the terminal commands don't involve Claude.

## What it keeps, and for how long

Everything stays under your control until you delete it.

- **On your computer:** the `sessionferry-files` folder in your home folder holds your settings, the encryption key, encrypted copies, and any files that a sync replaced or deleted. Your passphrase isn't stored.
- **In your repository or cloud folder:** the latest encrypted copy from each computer. GitHub may hold on to replaced versions for a while.

**To delete it all,** delete the `sessionferry-data` repository on GitHub (or the `sessionferry-sync` folder on your cloud drive), then the `sessionferry-files` folder and the SessionFerry icon on each computer. Your chats and code stay where they are.

## What it changes in Claude

- It sets `cleanupPeriodDays` to 3650 in Claude's settings when chats arrive, because Claude Code deletes chats older than 30 days by default. `--no-retention` leaves it alone.
- Chats that skipped all permission checks go back to asking. It never loosens a permission.

## Our website

[superqa-ai.github.io/sessionferry](https://superqa-ai.github.io/sessionferry/) sets no cookies and has no analytics. GitHub hosts it and may log visits, including IP addresses.

## Children

SessionFerry is a tool for software developers. It isn't aimed at children.

## Questions and changes

Ask in [GitHub Issues](https://github.com/SuperQA-ai/sessionferry/issues). Issues are public, so don't include private details. Changes to this page are listed in [its history](https://github.com/SuperQA-ai/sessionferry/commits/main/PRIVACY.md).

SessionFerry is made by [SuperQA](https://superqa.ai). It isn't made or supported by Anthropic. Last updated: 25 December 2026.
