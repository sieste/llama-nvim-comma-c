-- Loaded automatically at startup. Sets up the default ",c" mappings unless
-- require("llama_comma_c").setup() was already called from the user's config.
if vim.g.loaded_llama_comma_c then return end
vim.g.loaded_llama_comma_c = true

if vim.fn.has("nvim-0.10") == 0 then
  vim.notify("llama-nvim-comma-c needs Neovim 0.10 or later", vim.log.levels.ERROR)
  return
end

local m = require("llama_comma_c")
if not m._configured then m.setup() end
