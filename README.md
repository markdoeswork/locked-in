# locked-in

Stay in Neovim while Claude Code works in a herdr pane.

**`:Locked` (`<leader>il`)** opens this space's Claude conversation as a Neovim buffer. It looks like Claude Code's own output: oldest at the top, newest at the bottom, in Claude's colours.

```
> fix the login bug

● Looking at it.

● Read(lua/auth.lua)
  ⎿  Read 120 lines

● Update(lua/auth.lua)
  ⎿  Updated lua/auth.lua with 1 addition and 1 removal
     41   local function login(user)
     42 -   if user.name then
     42 +   if user and user.name then
────────────────────────────────────────
❯ the prompt you're writing
────────────────────────────────────────
  Claude "Fix login bug" · ready   <C-s> send · <C-p>/<C-n> history
```

The prompt is the last lines of the same buffer, not a separate window. `G` takes you there, and Claude's new output appears above it as it arrives.

It's plain text, so every vim motion, search, yank and visual mode works. Opening it is fast: it reads only the transcript bytes added since last time, and it never calls git.

Keys in the conversation:
- `i` `a` `o` `I` `A` `O` anywhere: jump to the prompt and start typing. Other edits above the prompt are undone right away, since that part is redrawn from the transcript.
- `<C-s>` sends the prompt from normal or insert mode. `<CR>` in the prompt also sends.
- `<Up>` on the prompt's first line brings back the prompt you sent before, as in Claude's input. `<Down>` on its last line goes forward again, and past the newest it restores what you were writing. `<C-p>`/`<C-n>` do the same from anywhere in the prompt.
- `<C-v>` in the prompt pastes the clipboard's image as `[Image #1]`, with a small thumbnail under the prompt. A copied image file (from a file manager) or a copied path to one works too. Claude gets it as an attachment, the same as pasting an image into Claude itself. `:LockedPasteImage` does the same from normal mode. Images in prompts you've already sent, pasted here or in Claude itself, show under the prompt in the conversation: at full resolution through snacks.nvim's image module when the terminal supports kitty graphics (herdr passes them through), otherwise as half-block thumbnails.
- `<C-c>` clears the prompt. `u` brings it back.
- `<S-Up>`/`<S-Down>` jump to your previous/next prompt in the conversation and scroll it to the top of the window. `<S-Down>` past the last one returns to the input. `[[`/`]]` do the same in normal mode.
- Edits show their diff, like Claude does: from Edit and Write, and from shell commands that changed files. `gf` or `<CR>` on a diff line opens the file at that line.
- `gf`/`gF` open the file under the cursor (`path:42` and `path#L42` go to the line) or the URL. The file opens in the previous window, not over the conversation. `<C-w>f` opens it in a split, `<C-w>gf` in a tab.
- `q` closes the window.

Sending goes through herdr: `herdr agent prompt` pastes the text into the Claude pane in this herdr workspace and presses Enter, as if you had typed it there. Nothing is sent while Claude has a menu or panel open, since the text would land in the menu. Press `<C-s>` again to send anyway. After a `/command` that opens a menu (`/model`, `/config`), the Claude pane comes forward so you can finish there.

It follows the session across `/clear` and a Claude restart.

**`:LockedPrompt` (`<leader>ip`)** opens the conversation and starts typing in the prompt.

**`:LockedSend` (`<leader>is`)** adds `@file:line` (or the selected lines as a code block) to the prompt. If the conversation isn't on screen, it opens to the right.

**`:LockedLayout` (`<leader>iL`)** moves this space's Claude pane directly under Neovim at a quarter of the height.

Also:

- **Branch signs** put a mark left of the line number on every line the branch changed. "Changed" means different from where the branch left `origin/HEAD`, `main` or `master` (the merge-base), whether committed or not. The marks stay after you commit and push, so the whole PR stays visible. gitsigns, at its default base, marks what changed since the last commit to the right of the number:
  ```
  ┃ 41  ▎   changed on the branch, and not committed yet
  ┃ 42      changed on the branch, already committed
  ```
  The marks follow unsaved edits and pick up a checkout or rebase when you switch buffers or refocus Neovim. **`:LockedGutter`** turns them on or off. The left/right split comes from the snacks (LazyVim) statuscolumn. With a plain `signcolumn`, set it to `auto:2` or `yes:2` to see both.
- **`:LockedToggle`** shows or hides the Claude pane by zooming the nvim pane. **`:LockedFocus`** jumps to the Claude pane.
- **`require("locked_in.claude").ask(prompt, cwd, opts, cb)`** makes a one-shot Claude call that forks the live session. It answers with the conversation's context, and nothing is added to the conversation or saved to disk. nvim-katas uses it as its `claude` backend.

The colours are highlight groups you can override: `LockedInUser` (your prompts' background), `LockedInClaude`, `LockedInSuccess`, `LockedInError`, `LockedInDim`, `LockedInTool`, `LockedInRule` and `LockedInPrompt`.

## How it finds "the Claude session for this space"

No hooks are needed:
- `herdr agent list` gives the space's Claude pane.
- `~/.claude/sessions/<pid>.json` gives each live Claude process's session id and cwd.
- `/proc/<pid>/environ` holds the `HERDR_PANE_ID` that process started in, which joins the two exactly.
- On macOS, or outside herdr, it falls back to the newest session whose cwd matches.

## Needs

- Neovim 0.10 or newer.
- herdr, for send, toggle and focus. Reading the conversation works without it.
- The `claude` CLI, for `claude.ask`.
- For images: `wl-paste` (Wayland), `xclip` (X11) or `pngpaste` (macOS) to read the clipboard, and ImageMagick for thumbnails. Thumbnails need `termguicolors`. Change their size with `image_preview = { cols = 32, rows = 10 }`, or turn them off with `image_preview = false`.

## Setup (lazy.nvim)

```lua
{
  dir = "~/projects/locked-in",
  lazy = false,
  opts = {
    -- kata_model = nil,               -- model for claude.ask; it must fit the forked session's context
    -- kata_fast = false,              -- fast mode for claude.ask
    -- gutter = { base = "origin/develop" },  -- branch signs: diff against this instead; false turns them off
    -- keymaps = false,                -- or override any of the defaults below
  },
}
```

Default keymaps:

| Keys | Action |
|---|---|
| `<leader>ii` | toggle the Claude pane |
| `<leader>if` | focus the Claude pane |
| `<leader>il` | conversation |
| `<leader>ip` | conversation, typing in the prompt |
| `<leader>iL` | dock Claude under Neovim |
| `<leader>is` | add the location or selection to the prompt |
| `<leader>ig` | toggle branch signs |
