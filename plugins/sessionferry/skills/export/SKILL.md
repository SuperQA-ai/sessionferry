---
name: export
description: Pack this computer's Claude Code sessions (desktop app and command line), with their full conversations and memory notes, into one file to move to another computer. Use when the user wants to export, back up or move their Claude Code sessions.
argument-hint: "[--with-code] [project folder, or nothing for everything]"
allowed-tools: Bash(perl "${CLAUDE_PLUGIN_ROOT}/scripts/sessionferry.pl" scan *) Bash(perl "${CLAUDE_PLUGIN_ROOT}/scripts/sessionferry.pl" export *)
---

Export the user's Claude Code sessions. What the user asked for, if anything: $ARGUMENTS

1. Decide whether to pack the code too. If the user asked for their code, or for the whole move, add `--with-code`. If they didn't say, ask once: sessions only, or sessions and code? With code, the bundle also holds everything in the project folders, uncommitted work and files like `.env` included.

2. Run the export with the Bash tool. Add `--project "<full path>"` once per folder only if the user named folders. With a lot of code it can take several minutes, so give the command a long timeout.

   ```bash
   perl "${CLAUDE_PLUGIN_ROOT}/scripts/sessionferry.pl" export
   ```

3. Tell the user, in plain words:
   - where the bundle is, how big it is, and how many conversations and app sessions it holds
   - that this conversation is included only up to now, so they should export again as the last step if they keep working
   - without `--with-code`: **every code folder the output lists as uncommitted, unpushed or not in git.** The bundle has no code in it. This is the easiest thing to lose in a move, so don't shorten the list to "some folders". Mention that `--with-code` would pack it.
   - with `--with-code`: which folders were packed, every WARNING in the output (files with likely secrets, files that couldn't be read), and what was left out
   - to keep the bundle private: it holds full conversations, including any passwords or keys that appear in them. Suggest a USB drive or AirDrop.
   - the next step on the new computer: install this plugin there and run `/sessionferry:import`

Don't upload the bundle anywhere, and don't commit or push the user's code, unless they ask you to.
