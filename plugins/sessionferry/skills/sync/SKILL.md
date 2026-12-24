---
name: sync
description: Keep Claude Code sessions (desktop app and command line) in step between the user's own computers through an encrypted folder on their cloud drive. Use when the user wants to sync sessions, set up session sync, or send their latest sessions to their other computer.
argument-hint: "[shared folder, the first time]"
allowed-tools: Bash(perl "${CLAUDE_PLUGIN_ROOT}/scripts/sessionferry.pl" sync --send-only)
---

Sync the user's Claude Code sessions. What the user asked for, if anything: $ARGUMENTS

First, send this computer's sessions. This works while Claude is open and changes no sessions here:

```bash
perl "${CLAUDE_PLUGIN_ROOT}/scripts/sessionferry.pl" sync --send-only
```

- **It worked:** tell the user what was sent and what is waiting from their other computers. To bring those in, they quit the Claude app and double-click the file the script names. This conversation is sent only up to now.
- **"Sync isn't set up":** set it up, as described below.
- **"This needs your passphrase once":** the user has to double-click the file it names and type the passphrase there. **Never ask for the passphrase in this chat, never type or pass it yourself, and if the user writes it here, tell them to choose a different one.**
- **Anything else:** explain the message. Don't delete sync files to get past it unless the user agrees.

## Setting it up, once per computer

1. Ask for a folder that the user's cloud drive (OneDrive, Dropbox, Google Drive, iCloud Drive) keeps on all their computers. It must be private to them, not shared with other people. Explain that their full conversations go there, encrypted with a passphrase only they know.
2. Run the setup. It uploads nothing. Add `--project "<full path>"` once per folder only if the user wants to sync some projects and not others.

   ```bash
   perl "${CLAUDE_PLUGIN_ROOT}/scripts/sessionferry.pl" sync-setup --folder "<full path of the shared folder>"
   ```

3. Give the user the steps the script prints. Add that:
   - the first sync asks for a passphrase, in that window. They choose it on the first computer and type the same one on the others. It can't be recovered.
   - they should finish the first computer, and let the cloud drive finish uploading, before starting the second
   - receiving raises `cleanupPeriodDays` to 3650 in Claude's settings, because Claude Code deletes conversations older than 30 days by default. Add `--no-retention` to the setup if they don't want that.

If a sync reports a folder as SKIPPED, ask where that project is on this computer and run the setup again with `--map 'FOLDER ON THE OTHER COMPUTER=FOLDER HERE'`, in single quotes. If the sessions belong to a different account, let the user choose; never pick an `--account` value for them.

Sync doesn't move code. The user's code belongs in git.
