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
  -- Action keys inside the float.
  keymaps = { accept = "a", reject = "r", cancel = "q" },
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
end

return M
