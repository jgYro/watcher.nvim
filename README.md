# watcher.nvim

Review external file changes before reloading.

When a file you have open is changed by another program — a formatter, an AI
tool, `git checkout`, another editor — watcher.nvim doesn't silently reload it.
It pops a **floating, scrollable, syntax-highlighted diff** of your buffer vs.
what's now on disk, and lets you decide:

- **`a` accept** → take the change (reload the buffer from disk)
- **`r` reject** → discard it (write your buffer back over the file)
- **`q` / `<Esc>` cancel** → leave things as-is (won't re-prompt until the file
  changes again)

```
  ╭───────────── external change: src/main.go ─────────────╮
  │ --- buffer (yours)                                     │
  │ +++ disk (external)                                    │
  │ @@ -10,3 +10,4 @@                                       │
  │ -  json.NewEncoder(w).Encode(msg)                      │
  │ +  _ = json.NewEncoder(w).Encode(msg)                  │
  │ +  log.Println("served")                               │
  ╰──────────── a accept   r reject   q cancel ────────────╯
```

Detection is event-driven (focus / idle / buffer-enter) plus a 1s background
poll, so the prompt appears on its own even while you sit idle.

> To take the change **and** tweak it, just **accept** — the buffer stays
> editable, so edit and `:w` afterward. (Editing the *old* version is normal
> editing; this is only for reviewing *external* changes.)

## Requirements

Neovim 0.10+ (uses `vim.uv`, `vim.diff`, floating-window `footer`).

## Install

`vim.pack` (Neovim 0.12+):

```lua
vim.pack.add({ "https://github.com/jgYro/watcher.nvim" })
require("watcher").setup()
```

[lazy.nvim](https://github.com/folke/lazy.nvim):

```lua
{ "jgYro/watcher.nvim", opts = {} }
```

## Configuration

`setup()` takes a table; defaults:

```lua
require("watcher").setup({
  enabled = true,
  poll_interval = 1000,           -- ms; 0 disables the idle poll
  events = {
    "FocusGained", "BufEnter",
    "CursorHold", "CursorHoldI", "TermLeave",
  },
  auto_reload_unmodified = false, -- true: reload clean buffers silently
  border = "rounded",
  width = 0.85,                   -- fraction of columns (absolute if > 1)
  height = 0.8,                   -- fraction of lines   (absolute if > 1)
  keymaps = { accept = "a", reject = "r", cancel = "q" },

  -- Optionally watch the whole cwd (recursively) for changes & new files.
  watch_cwd = {
    enabled = false,
    respect_gitignore = true,
    ignore = {},                  -- extra paths/globs, e.g. { "node_modules", "*.log" }
    debounce = 200,               -- ms to coalesce bursts of events
    keymaps = { open = "o", diff = "d", dismiss = "x" },
  },
})
```

watcher sets `autoread` off, since it handles external changes itself.

## Watching the whole project

With `watch_cwd.enabled = true`, watcher also watches the working directory
**recursively** for external changes and **newly created files**. Files that
are already open use the buffer prompt above; files that aren't open get a
small prompt:

```
  ╭ new file: internal/db.go ╮
  │  o   open in a buffer    │
  │  d   view diff           │
  │  x   dismiss             │
  ╰──────────────────────────╯
```

- **`o`** open the file in a buffer (the buffer flow then applies to further edits)
- **`d`** view its diff (`git diff`, or the file's contents if new/untracked)
- **`x` / `<Esc>`** dismiss

`.gitignore` is respected (when `respect_gitignore = true` and inside a repo),
`.git/` is always skipped, and `ignore` adds your own paths/globs (matched
against full and cwd-relative paths). Bursts are debounced and prompts are
shown one at a time. The watch follows `:cd`.

> Recursive filesystem watching via libuv works on **macOS and Windows**; on
> **Linux** only the top-level directory is watched.

## Commands

- `:WatcherToggle` — toggle detection on/off for the session.

## How it works

`autoread` is off, so a detected change fires `FileChangedShell`; watcher sets
`v:fcs_choice = ""` (don't auto-reload) and opens the diff float. **Accept**
runs `:edit!`, **reject** runs `:write!`, **cancel** records the file's mtime
so it won't re-prompt until the file changes again.
