-- :checkhealth llama_comma_c
local M = {}

function M.check()
  local h = vim.health
  local cfg = require("llama_comma_c").config
  h.start("llama-nvim-comma-c")

  if vim.fn.has("nvim-0.10") == 1 then
    h.ok("Neovim " .. tostring(vim.version()))
  else
    h.error("Neovim 0.10 or later is required")
  end

  if vim.fn.executable("curl") == 1 then
    h.ok("curl found")
  else
    h.error("curl not found", "Install curl; requests are sent with it")
  end

  h.info("endpoint: " .. cfg.url)
  h.info("keymap: " .. tostring(cfg.keymap))
  local base = cfg.url:gsub("/v1/chat/completions$", "")
  local res = vim.system({ "curl", "-s", "-m", "3", "-o", "/dev/null", "-w", "%{http_code}", base .. "/health" }):wait()
  if res.code == 0 and res.stdout == "200" then
    h.ok("server is up (" .. base .. "/health returned 200)")
  elseif res.code == 0 then
    h.warn("server answered " .. base .. "/health with HTTP " .. res.stdout,
      "Not llama-server? Other OpenAI-compatible servers may not have /health; try ,c anyway")
  else
    h.error("can't reach " .. base, "Start llama-server, or set `url` in setup()")
  end
end

return M
