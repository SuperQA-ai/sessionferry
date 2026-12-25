---
name: open
description: Put the SessionFerry icon on this computer's Desktop and open its window, where the user sends or gets their Claude Code sessions and code with one click. Use when the user wants the SessionFerry window, app, icon or buttons.
allowed-tools: Bash(perl "${CLAUDE_PLUGIN_ROOT}/scripts/sessionferry.pl" app)
---

```bash
perl "${CLAUDE_PLUGIN_ROOT}/scripts/sessionferry.pl" app
```

Tell the user where the icon is and that the window is open. From now on they only need the icon, not this command:

- **Send from this computer**, before they switch. Claude can stay open.
- **Get the latest here**, on the other computer. Claude has to close for that; the window says how, and opens it again afterwards.

The folders that sync are at the top of the window. **Change** adds folders, leaves some out, and sets where a folder goes when the computers are laid out differently.

The first time, the window offers to set up sync through a private GitHub repository in their own account and asks for a passphrase. **Never ask for the passphrase in this chat.** If it says they aren't signed in to GitHub, they run `gh auth login` in a terminal themselves.
