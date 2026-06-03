-- watcher.nvim load guard + commands. The plugin does nothing until you call
-- require("watcher").setup{}; this file only registers user commands.
if vim.g.loaded_watcher then
  return
end
vim.g.loaded_watcher = true

vim.api.nvim_create_user_command("WatcherToggle", function()
  require("watcher").toggle()
end, { desc = "Toggle watcher external-change detection" })
