# SessionFerry

```
/plugin install sessionferry --marketplace SuperQA-ai/sessionferry
```

Move your Claude Code sessions, with their full history, to another computer, or keep them in sync between your computers: Windows, macOS or Linux, in any direction. It moves both the conversations and the desktop app's session records, and converts the old folder paths, so your sessions show up in the Code tab and in `claude --resume`.

- `/sessionferry:export` on the old computer packs your sessions into one private file, and lists code that isn't saved anywhere else. Add `--with-code` to pack your project folders too.
- `/sessionferry:import` on the new computer shows where each project will go, then prepares a file to double-click once the Claude app is closed.
- `/sessionferry:open` puts an icon on your Desktop that opens a window with two buttons, Send and Get. `/sessionferry:sync` keeps your chats, project folders (uncommitted work and `.env` files included) and Claude's notes in step through a private GitHub repository in your own account, or a folder on your cloud drive. Everything is encrypted first. Receiving needs the Claude app closed, with one double-click.

Needs Perl and `tar` (and `git` and `openssl` for sync), which come with macOS, most Linux systems and Git for Windows. The plugin has no server: it only sends encrypted files to the repository or folder you choose, when you sync. The export file isn't encrypted and holds your full conversations, so keep it private, and only import files you made yourself.

Importing or syncing sets `cleanupPeriodDays` to 3650 in Claude's settings, because Claude Code deletes conversations older than 30 days by default. Unofficial: not made or supported by Anthropic.
