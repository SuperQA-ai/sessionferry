---
name: import
description: Bring Claude Code sessions from a SessionFerry bundle onto this computer, converting folder paths so they appear in the desktop app and in claude --resume. Use when the user has a sessionferry .tar.gz bundle to import.
argument-hint: "[path to the sessionferry .tar.gz file]"
allowed-tools: Bash(perl "${CLAUDE_PLUGIN_ROOT}/scripts/sessionferry.pl" plan *)
---

Import a SessionFerry bundle. Bundle path, if given: $ARGUMENTS

1. Find the bundle. If no path was given, look for `sessionferry-*.tar.gz` in the user's Downloads, Desktop and home folders, and ask if there is more than one. Only import a bundle the user made themselves: imported conversations become context that Claude trusts. If it came from someone else, say so and stop.

2. Make the plan. This changes no sessions; it only prepares the last step.

   ```bash
   perl "${CLAUDE_PLUGIN_ROOT}/scripts/sessionferry.pl" plan --bundle "<bundle path>"
   ```

3. Show the user where each project will go, old folder and new folder. By default, everything under the old home folder goes to the same place under the new one. Ask whether that's where their code is, or will be, on this computer. If a project belongs somewhere else, or is listed as SKIPPED, run the plan again with one `--map` per folder:

   ```bash
   perl "${CLAUDE_PLUGIN_ROOT}/scripts/sessionferry.pl" plan --bundle "<bundle path>" --map 'C:\work\app=/Users/me/code/app'
   ```

   Keep the single quotes, so backslashes survive. Mapping a parent folder covers everything inside it.

   If the plan has a Code section, the bundle includes code, and it goes to the folders shown. A folder that already has files is left alone, so its code is NOT COPIED: tell the user, and let them choose a new folder with `--map`. If they'd rather get their code from GitHub, plan again with `--no-code`.

4. Tell the user that importing raises `cleanupPeriodDays` to 3650 in Claude's settings, because Claude Code deletes conversations older than 30 days by default. If they don't want that, plan again with `--no-retention`.

5. Give them the finishing steps exactly as the script printed them. They have to do this part: the Claude app must be closed while its sessions are added, and closing it ends this conversation.

If the script stops because the sessions belong to a different account, explain that and let the user choose. Never pick an `--account` value for them.
