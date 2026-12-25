---
name: sync
description: Keep Claude Code sessions (desktop app and command line), the code they belong to and Claude's notes in step between the user's own computers through their own private GitHub repository, or a folder on their cloud drive, encrypted. Use when the user wants to sync sessions, set up session sync, or send their latest sessions to their other computer.
argument-hint: "[nothing for GitHub, or a shared folder, the first time]"
allowed-tools: Bash(perl "${CLAUDE_PLUGIN_ROOT}/scripts/sessionferry.pl" sync --send-only)
---

Sync the user's Claude Code sessions and project folders. What the user asked for, if anything: $ARGUMENTS

First, send what's on this computer. This works while Claude is open and changes nothing here. With a lot of code, the first time can take several minutes, so give it a long timeout:

```bash
perl "${CLAUDE_PLUGIN_ROOT}/scripts/sessionferry.pl" sync --send-only
```

- **It worked:** tell the user what was sent and what is waiting from their other computers. On their other computer, they quit the Claude app and run `perl ~/sessionferry-files/sessionferry.pl pull` in a terminal (the first time there, see the last section). This conversation is sent only up to now. Pass on every line that starts with `!`.
- **"Sync isn't set up":** set it up, as described below.
- **"This needs your passphrase once":** the user has to double-click the file it names and type the passphrase there. **Never ask for the passphrase in this chat, never type or pass it yourself, and if the user writes it here, tell them to choose a different one.**
- **Anything else:** explain the message. Don't delete sync files to get past it unless the user agrees.

If they'd rather click than type, `/sessionferry:open` gives them a window with two buttons.

## Setting it up, once per computer

1. Tell the user how it works and get their OK: SessionFerry makes a **private** repository called `sessionferry-data` in their own GitHub account (or uses the one their other computer made). Their full conversations and everything in their project folders go there, uncommitted work and files like `.env` included, encrypted on this computer with a passphrase only they know. If they want only the chats, add `--no-code` in the next step.
2. Run the setup. It sends nothing yet. Add `--project "<full path>"` once per folder only if the user wants to sync some projects and not others.

   ```bash
   perl "${CLAUDE_PLUGIN_ROOT}/scripts/sessionferry.pl" sync-setup --github
   ```

   - **Not signed in to GitHub, or `gh` is missing:** the user runs `gh auth login` in a terminal themselves. Never ask for a GitHub password or token.
   - **Another Git service, or a repository they made themselves:** use `--repo <address>` instead of `--github`. It must be private.
   - **They prefer a cloud drive app they already have** (OneDrive, Dropbox, Google Drive, iCloud Drive): use `--folder "<full path>"` with a folder the drive keeps on all their computers and that isn't shared with other people.

3. Give the user the steps the script prints. Add that:
   - the first sync asks for a passphrase, in that window. They choose it on the first computer and type the same one on the others. It can't be recovered.
   - they should finish the first computer before starting the second (with a shared folder, let the cloud drive finish uploading too)
   - receiving raises `cleanupPeriodDays` to 3650 in Claude's settings, because Claude Code deletes conversations older than 30 days by default. Add `--no-retention` to the setup if they don't want that.

If a sync reports a folder as SKIPPED, they can choose its place under All folders in the window (`/sessionferry:open`). Or ask where that project is on this computer and run the setup again with `--map 'FOLDER ON THE OTHER COMPUTER=FOLDER HERE'`, in single quotes. If the sessions belong to a different account, let the user choose; never pick an `--account` value for them.

## Their other computer, the first time

They need Git, GitHub's `gh` tool and, for the app's sidebar, the Claude app signed in with the Code tab opened once. Then, in a terminal with the Claude app closed:

```bash
gh auth login
gh repo clone SuperQA-ai/sessionferry ~/sessionferry
perl ~/sessionferry/plugins/sessionferry/scripts/sessionferry.pl pull
```

It asks for the same passphrase. Folders like `node_modules` aren't synced, so they run `npm install` or similar once.
