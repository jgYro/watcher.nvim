-- watcher.nvim
--
-- Watch open files for changes made by external programs (formatters, AI,
-- `git checkout`, another editor, ...) and, instead of silently reloading,
-- show a floating, scrollable, syntax-highlighted diff with three choices:
--   accept  -> take the change (reload the buffer from disk)
--   reject  -> discard it (write your buffer back over the file)
--   cancel  -> leave things as-is (won't re-prompt until the file changes again)

local M = {}

---@class watcher.Config
local defaults = {
  enabled = true,
  -- Background poll so changes are noticed while you sit idle (ms; 0 disables).
  poll_interval = 1000,
  -- Events that also trigger a :checktime.
  events = { "FocusGained", "BufEnter", "CursorHold", "CursorHoldI", "TermLeave" },
  -- When true, a buffer with no unsaved edits reloads silently (no prompt).
  -- Default false: prompt on every external change.
  auto_reload_unmodified = false,
  -- Floating window.
  border = "rounded",
  width = 0.85, -- fraction of columns (or absolute columns if > 1)
  height = 0.8, -- fraction of lines (or absolute lines if > 1)
  -- Action keys inside the buffer-vs-disk float.
  keymaps = { accept = "a", reject = "r", cancel = "q" },

  -- Optionally watch the whole working directory (recursively) for external
  -- changes and newly created files, and prompt for any that AREN'T open in a
  -- buffer (open ones use the buffer flow above).
  watch_cwd = {
    enabled = false,
    respect_gitignore = true,
    -- Extra paths/globs to ignore (matched against full and cwd-relative
    -- paths; plain substrings and globs both work), e.g.
    -- { "node_modules", "*.log", "dist/", ".DS_Store" }.
    ignore = {},
    debounce = 200, -- ms to coalesce bursts of filesystem events
    keymaps = { open = "o", diff = "d", dismiss = "x" },
  },
}

M.config = vim.deepcopy(defaults)

-- buf -> true while its prompt is open (avoid stacking prompts)
local prompting = {}
-- buf -> mtime that was cancelled (don't re-prompt until it changes again)
local acked = {}

local function file_mtime(buf)
  return vim.fn.getftime(vim.api.nvim_buf_get_name(buf))
end

local function dimension(value, total)
  return value > 1 and math.floor(value) or math.floor(total * value)
end

-- Apply a decision for `buf`.
local function resolve(buf, action)
  prompting[buf] = nil
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  if action == "accept" then
    acked[buf] = nil
    vim.api.nvim_buf_call(buf, function()
      vim.cmd("edit!")
    end)
  elseif action == "reject" then
    acked[buf] = nil
    vim.api.nvim_buf_call(buf, function()
      vim.cmd("write!")
    end)
  else
    -- cancelled: don't re-prompt until the file changes again on disk
    acked[buf] = file_mtime(buf)
  end
end

-- Floating diff of buffer (yours) vs disk (external), with action keys.
local function open_float(buf)
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local path = vim.api.nvim_buf_get_name(buf)
  local mine = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n") .. "\n"
  local disk = table.concat(vim.fn.readfile(path), "\n") .. "\n"
  local diff = vim.diff(mine, disk, { ctxlen = 3 })

  -- File touched but content identical (whitespace/mtime only): just reload.
  if diff == nil or diff == "" then
    resolve(buf, "accept")
    return
  end

  local name = vim.fn.fnamemodify(path, ":~:.")
  local lines = vim.split("--- buffer (yours)\n+++ disk (external)\n" .. diff, "\n", { trimempty = true })

  local fbuf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(fbuf, 0, -1, false, lines)
  vim.bo[fbuf].filetype = "diff"
  vim.bo[fbuf].modifiable = false
  vim.bo[fbuf].bufhidden = "wipe"

  local cfg = M.config
  local km = cfg.keymaps
  local width = math.min(dimension(cfg.width, vim.o.columns), vim.o.columns - 2)
  local height = math.max(3, math.min(#lines, dimension(cfg.height, vim.o.lines)))
  local win = vim.api.nvim_open_win(fbuf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = math.floor((vim.o.lines - height) / 2 - 1),
    col = math.floor((vim.o.columns - width) / 2),
    border = cfg.border,
    title = " external change: " .. name .. " ",
    title_pos = "center",
    footer = string.format(" %s accept   %s reject   %s cancel ", km.accept, km.reject, km.cancel),
    footer_pos = "center",
  })
  vim.wo[win].cursorline = true

  local function close()
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
  end
  -- Close the float, then run the action next tick so the buffer mutation
  -- (edit!/write!) isn't blocked by textlock from the keypress.
  local function act(action)
    return function()
      close()
      vim.schedule(function()
        resolve(buf, action)
      end)
    end
  end
  local kopts = { buffer = fbuf, nowait = true, silent = true }
  vim.keymap.set("n", km.accept, act("accept"), kopts)
  vim.keymap.set("n", km.reject, act("reject"), kopts)
  vim.keymap.set("n", km.cancel, act(nil), kopts)
  vim.keymap.set("n", "<Esc>", act(nil), kopts)
end

local function on_external_change(buf)
  if not M.config.enabled then
    return
  end
  if acked[buf] == file_mtime(buf) then
    return -- this version was already cancelled
  end
  if prompting[buf] then
    return -- a prompt is already open for this buffer
  end
  prompting[buf] = true
  vim.schedule(function()
    open_float(buf)
  end)
end

------------------------------------------------------------------------------
-- Optional: watch the whole working directory recursively for external
-- changes and new files, and prompt (open / diff / dismiss) for any that are
-- NOT open in a buffer (open ones go through the buffer flow above). Respects
-- .gitignore plus a user ignore list.
--
-- NOTE: recursive filesystem watching via libuv works on macOS and Windows;
-- on Linux only the top-level directory is watched.
------------------------------------------------------------------------------

local cwd = { handle = nil, timer = nil, pending = {}, queue = {}, busy = false, root = nil, is_git = false }

local function to_rel(path)
  return vim.fn.fnamemodify(path, ":.")
end

local function is_open(path)
  local b = vim.fn.bufnr(path)
  return b ~= -1 and vim.api.nvim_buf_is_loaded(b)
end

local function config_ignored(path)
  local rel = to_rel(path)
  for _, pat in ipairs(M.config.watch_cwd.ignore) do
    if path:find(pat, 1, true) or rel:find(pat, 1, true) then
      return true
    end
    local re = vim.fn.glob2regpat(pat)
    if vim.fn.match(path, re) >= 0 or vim.fn.match(rel, re) >= 0 then
      return true
    end
  end
  return false
end

-- Set of cwd-relative paths that git ignores (empty if disabled / not a repo).
local function git_ignored_set(rel_paths)
  if not (M.config.watch_cwd.respect_gitignore and cwd.is_git) or #rel_paths == 0 then
    return {}
  end
  local out = vim.fn.systemlist({ "git", "-C", cwd.root, "check-ignore", "--stdin" }, rel_paths)
  local set = {}
  for _, p in ipairs(out) do
    set[p] = true
  end
  return set
end

-- "new file" / "external change" label via git status (best effort).
local function describe(path)
  if not cwd.is_git then
    return "external change"
  end
  local st = vim.fn.systemlist({ "git", "-C", cwd.root, "status", "--porcelain", "--", path })[1]
  if st and (st:match("^%?%?") or st:match("^A")) then
    return "new file"
  end
  return "external change"
end

local function open_scratch_float(lines, ft, title)
  local fbuf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(fbuf, 0, -1, false, lines)
  vim.bo[fbuf].filetype = ft
  vim.bo[fbuf].modifiable = false
  vim.bo[fbuf].bufhidden = "wipe"
  local width = math.min(math.floor(vim.o.columns * 0.85), vim.o.columns - 2)
  local height = math.max(3, math.min(#lines, math.floor(vim.o.lines * 0.8)))
  local win = vim.api.nvim_open_win(fbuf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = math.floor((vim.o.lines - height) / 2 - 1),
    col = math.floor((vim.o.columns - width) / 2),
    border = M.config.border,
    title = title,
    title_pos = "center",
  })
  vim.wo[win].cursorline = true
  return fbuf, win
end

-- Show `git diff` for the file, or its content if new/untracked.
local function show_diff(path)
  local lines
  if cwd.is_git then
    local diff = vim.fn.systemlist({ "git", "-C", cwd.root, "diff", "--", path })
    if vim.v.shell_error == 0 and #diff > 0 then
      lines = diff
    end
  end
  if not lines then
    lines = { "+++ " .. to_rel(path) .. " (new / untracked)", "" }
    for _, l in ipairs(vim.fn.readfile(path)) do
      lines[#lines + 1] = "+" .. l
    end
  end
  local fbuf, win = open_scratch_float(lines, "diff", " diff: " .. to_rel(path) .. " ")
  vim.keymap.set("n", "q", function()
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
  end, { buffer = fbuf, nowait = true })
  vim.keymap.set("n", "<Esc>", function()
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
  end, { buffer = fbuf, nowait = true })
end

-- Prompt for one unopened path: open / diff / dismiss.
local function prompt_cwd(path, done)
  local km = M.config.watch_cwd.keymaps
  local lines = {
    "  " .. km.open .. "   open in a buffer",
    "  " .. km.diff .. "   view diff",
    "  " .. km.dismiss .. "   dismiss",
  }
  local fbuf, win = open_scratch_float(lines, "", " " .. describe(path) .. ": " .. to_rel(path) .. " ")
  local function close()
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
  end
  local kopts = { buffer = fbuf, nowait = true, silent = true }
  vim.keymap.set("n", km.open, function()
    close()
    vim.schedule(function()
      vim.cmd("edit " .. vim.fn.fnameescape(path))
      done()
    end)
  end, kopts)
  -- diff opens on top; closing it leaves this prompt so you can still act.
  vim.keymap.set("n", km.diff, function()
    show_diff(path)
  end, kopts)
  vim.keymap.set("n", km.dismiss, function()
    close()
    done()
  end, kopts)
  vim.keymap.set("n", "<Esc>", function()
    close()
    done()
  end, kopts)
end

local function process_queue()
  if cwd.busy then
    return
  end
  local path = table.remove(cwd.queue, 1)
  if not path then
    return
  end
  cwd.busy = true
  vim.schedule(function()
    prompt_cwd(path, function()
      cwd.busy = false
      process_queue()
    end)
  end)
end

local function flush_cwd()
  local paths = vim.tbl_keys(cwd.pending)
  cwd.pending = {}
  local candidates = {}
  for _, p in ipairs(paths) do
    local stat = vim.uv.fs_stat(p)
    if
      stat
      and stat.type == "file"
      and not p:find("/.git/", 1, true) -- never prompt for git internals
      and not is_open(p)
      and not config_ignored(p)
    then
      candidates[#candidates + 1] = p
    end
  end
  if #candidates == 0 then
    return
  end
  local ignored = git_ignored_set(vim.tbl_map(to_rel, candidates))
  for _, p in ipairs(candidates) do
    if not ignored[to_rel(p)] then
      cwd.queue[#cwd.queue + 1] = p
    end
  end
  process_queue()
end

local function stop_cwd_watch()
  if cwd.handle then
    cwd.handle:stop()
    cwd.handle:close()
    cwd.handle = nil
  end
  if cwd.timer then
    cwd.timer:stop()
    cwd.timer:close()
    cwd.timer = nil
  end
  cwd.pending, cwd.queue, cwd.busy = {}, {}, false
end

local function start_cwd_watch()
  stop_cwd_watch()
  cwd.root = vim.fn.getcwd()
  cwd.is_git = vim.fn.isdirectory(cwd.root .. "/.git") == 1
    or (vim.fn.systemlist({ "git", "-C", cwd.root, "rev-parse", "--is-inside-work-tree" })[1] == "true")
  cwd.timer = vim.uv.new_timer()
  cwd.handle = vim.uv.new_fs_event()
  cwd.handle:start(cwd.root, { recursive = true }, function(err, filename)
    if err or not filename then
      return
    end
    cwd.pending[cwd.root .. "/" .. filename] = true
    cwd.timer:stop()
    cwd.timer:start(M.config.watch_cwd.debounce, 0, vim.schedule_wrap(flush_cwd))
  end)
end

--- Toggle detection on/off.
function M.toggle()
  M.config.enabled = not M.config.enabled
  vim.notify("watcher " .. (M.config.enabled and "enabled" or "disabled"), vim.log.levels.INFO)
end

--- Set up watcher.nvim.
---@param opts? watcher.Config
function M.setup(opts)
  M.config = vim.tbl_deep_extend("force", vim.deepcopy(defaults), opts or {})

  -- We own external-change handling, so 'autoread' must be off (otherwise
  -- clean buffers reload silently and never reach our FileChangedShell hook).
  vim.o.autoread = false

  local group = vim.api.nvim_create_augroup("watcher", { clear = true })

  -- Trigger change detection on activity/focus.
  vim.api.nvim_create_autocmd(M.config.events, {
    group = group,
    callback = function()
      if vim.fn.getcmdwintype() == "" then
        vim.cmd("checktime")
      end
    end,
  })

  -- Decide what to do when a change is detected. Defining this autocmd
  -- overrides Neovim's default, so we set v:fcs_choice ourselves.
  vim.api.nvim_create_autocmd("FileChangedShell", {
    group = group,
    callback = function(ev)
      if vim.v.fcs_reason == "deleted" then
        vim.v.fcs_choice = "" -- file gone: keep the buffer untouched
        return
      end
      if M.config.auto_reload_unmodified and not vim.bo[ev.buf].modified then
        vim.v.fcs_choice = "reload"
        return
      end
      vim.v.fcs_choice = "" -- never auto-reload; the float decides
      on_external_change(ev.buf)
    end,
  })

  -- Background poll so changes are noticed while idle. Normal mode only, so it
  -- never interrupts typing or a focused prompt's input.
  if M.timer then
    M.timer:stop()
    M.timer:close()
    M.timer = nil
  end
  if M.config.poll_interval and M.config.poll_interval > 0 then
    M.timer = vim.uv.new_timer()
    M.timer:start(
      M.config.poll_interval,
      M.config.poll_interval,
      vim.schedule_wrap(function()
        if vim.api.nvim_get_mode().mode == "n" and vim.fn.getcmdwintype() == "" then
          vim.cmd("checktime")
        end
      end)
    )
  end

  -- Optional recursive cwd watching for files not open in a buffer.
  if M.config.watch_cwd.enabled then
    start_cwd_watch()
    vim.api.nvim_create_autocmd("DirChanged", {
      group = group,
      callback = start_cwd_watch,
    })
  else
    stop_cwd_watch()
  end
end

return M
