-- llama-nvim-comma-c: write with a local LLM (llama-server) straight into the buffer.
--
--   Normal mode  ,c  insert text at the cursor; the model works out what belongs there
--   Visual mode  ,c  replace the selection; asks for an instruction first
--                    (empty = let the model work out what to do with it)
--   <Esc>            (normal mode, while generating) stop immediately
--   u                undo the whole insert/replacement in one step
--
-- The whole buffer is sent with markers; the reply streams into the buffer.
-- Talks to any OpenAI-compatible /v1/chat/completions endpoint via curl.

local CURSOR = "<<<CURSOR>>>"
local SEL_START, SEL_END = "<<<SELECTION>>>", "<<<END>>>"
local INSERT_PROMPT = [[
You are a writing and coding assistant inside the Neovim text editor. The user
sends the full contents of the file they are editing. The marker ]] .. CURSOR .. [[ shows
where the cursor is. Work out what the user most likely wants written at the
cursor, and write it. For example:
- Source code, cursor at a function definition, signature, or a comment or
  docstring describing a function: write the function.
- Source code, cursor after a TODO or a comment describing the next step:
  write that code.
- Source code, cursor at an empty spot: write the next logical piece of code.
- An email or message, cursor at the top above the text: draft a reply.
- An email or message, cursor in an unfinished draft: continue the draft.
- Prose, notes or markdown, cursor inside or after a paragraph: continue the
  text in the same voice. Cursor under a heading with nothing below it: write
  that section.
- A list or table: add the next items or rows.
- Anything else: whatever text fits best at that point.

Rules:
- Output ONLY the text to insert. No explanations, no preamble, no comments
  about what you did, and no markdown code fences around code.
- Your output is spliced in exactly at the marker, so it must join seamlessly
  with the text before and after it: correct indentation, correct line breaks,
  and don't repeat text that is already there.
- Match the language, style, indentation and conventions of the file.
- Never output the marker itself.
]]

local REPLACE_PROMPT = [[
You are a writing and coding assistant inside the Neovim text editor. The user
sends the full contents of the file they are editing. The text between
]] .. SEL_START .. [[ and ]] .. SEL_END .. [[ is selected, and you write its replacement.

If the user gives an instruction, follow it. If not, work out the most likely
intent from the selection and its context. For example:
- A comment or pseudocode describing code: replace it with that code.
- Code: fix bugs and clean it up, keeping its behaviour.
- A TODO or an instruction written in the file: carry it out.
- A rough draft (prose, email, message): rewrite it clearly in the same voice.
- Bullet notes: turn them into prose.

Rules:
- Output ONLY the replacement text. No explanations, no preamble, no comments
  about what you changed, and no markdown code fences around code.
- Replace ONLY the selected text. The text before ]] .. SEL_START .. [[ and after
  ]] .. SEL_END .. [[ stays in the file unchanged, and your output is spliced in
  between them. So never rewrite or repeat any of it: if only part of a sentence
  is selected, your output must be a replacement for just that part, which
  reads correctly with the unchanged words on either side.
- Join seamlessly with the surrounding text: correct indentation, correct
  line breaks. Never output the markers.
- Match the language, style, indentation and conventions of the file.
]]

local M = {}
local ns = vim.api.nvim_create_namespace("llama_comma_c")
local job -- the running request, if any

local function notify(msg, level)
  vim.schedule(function() vim.notify("llama: " .. msg, level or vim.log.levels.INFO) end)
end

local function file_header(buf)
  local name = vim.api.nvim_buf_get_name(buf)
  return string.format("File: %s (filetype: %s)\n\n",
    name ~= "" and vim.fn.fnamemodify(name, ":t") or "[no name]",
    vim.bo[buf].filetype ~= "" and vim.bo[buf].filetype or "unknown")
end

function M.stop()
  if not job then return end
  job.cancelled = true
  if job.proc then pcall(function() job.proc:kill(9) end) end
  M.finish("stopped")
end

function M.finish(how)
  if not job then return end
  local j = job
  job = nil
  -- Whole-line replacement: the line break after the selection is still there,
  -- so drop a trailing newline from the reply rather than leave a blank line.
  if j.linewise and j.ends_with_nl and vim.api.nvim_buf_is_valid(j.buf) then
    local pos = vim.api.nvim_buf_get_extmark_by_id(j.buf, ns, j.mark, {})
    if #pos > 0 and pos[1] > 0 then
      local r = pos[1]
      if (vim.api.nvim_buf_get_lines(j.buf, r, r + 1, false)[1] or "") == "" then
        local prev = vim.api.nvim_buf_get_lines(j.buf, r - 1, r, false)[1]
        vim.api.nvim_buf_call(j.buf, function()
          pcall(vim.cmd.undojoin)
          vim.api.nvim_buf_set_text(j.buf, r - 1, #prev, r, 0, {})
        end)
      end
    end
  end
  pcall(vim.keymap.del, "n", "<Esc>", { buffer = j.buf })
  pcall(vim.api.nvim_buf_del_extmark, j.buf, ns, j.mark)
  if j.endmark then pcall(vim.api.nvim_buf_del_extmark, j.buf, ns, j.endmark) end
  local secs = (vim.uv.hrtime() - j.t0) / 1e9
  notify(string.format("%s (%d chunks, %.1fs)", how, j.chunks, secs))
end

-- Insert streamed text at the extmark, which moves along behind it. In visual
-- mode the selection is deleted when the first text arrives, so stopping before
-- that leaves it untouched.
local function insert(j, text)
  if j.cancelled or text == "" then return end
  if not vim.api.nvim_buf_is_valid(j.buf) then return M.stop() end
  local pos = vim.api.nvim_buf_get_extmark_by_id(j.buf, ns, j.mark, {})
  if #pos == 0 then return end
  vim.api.nvim_buf_call(j.buf, function()
    -- Cursor on a whitespace-only line: if the reply brings its own indentation,
    -- drop the line's existing indentation so it isn't doubled.
    if j.indent and not j.changed and text:match("^[ \t]") and pos[2] >= j.indent then
      vim.api.nvim_buf_set_text(j.buf, pos[1], pos[2] - j.indent, pos[1], pos[2], {})
      pos[2] = pos[2] - j.indent
      j.changed = true
    end
    if j.endmark then
      local e = vim.api.nvim_buf_get_extmark_by_id(j.buf, ns, j.endmark, {})
      vim.api.nvim_buf_set_text(j.buf, pos[1], pos[2], e[1], e[2], {})
      vim.api.nvim_buf_del_extmark(j.buf, ns, j.endmark)
      j.endmark = nil
      j.changed = true -- so the insert below joins the deletion's undo step
    end
    if j.changed then pcall(vim.cmd.undojoin) end -- one undo step for the whole reply
    vim.api.nvim_buf_set_text(j.buf, pos[1], pos[2], pos[1], pos[2], vim.split(text, "\n", { plain = true }))
  end)
  j.chunks = j.chunks + 1
  j.changed = true
  j.ends_with_nl = text:sub(-1) == "\n"
end

-- Clean up the start of a reply that continues the text before the cursor (see
-- line_start). Returns nil while more text is needed to decide.
local function join_start(before, text, final)
  local core = before:match("^(.-)%s*$")
  for _, junk in ipairs({ "</think>", core }) do
    -- A prefilled reply can start with a stray </think>. And servers that don't
    -- continue a prefilled reply may repeat the text before the cursor.
    if #text < #junk and not final and junk:sub(1, #text) == text then return nil end
    if text:sub(1, #junk) == junk then text = text:sub(#junk + 1) end
  end
  if #core < #before then -- the space before the cursor is already in the buffer
    text = text:gsub("^[ \t]+", "")
    if text == "" and not final then return nil end
  end
  return text
end

-- Strip a markdown code fence around the whole reply (the model sometimes adds
-- one despite the rules). Text is held back only while it could still be the
-- opening fence, or, once fenced, while the tail could be the closing fence.
local function feed(j, text, final)
  j.pending = j.pending .. text
  if not j.head_done then
    local nl = j.pending:find("\n", 1, true)
    local lead = j.pending:match("^%s*(.?)")
    if nl then
      if j.pending:sub(1, nl - 1):match("^%s*```[%w_+.-]*%s*$") then
        j.pending = j.pending:sub(nl + 1)
        j.fenced = true
      end
      j.head_done = true
    elseif (lead ~= "" and lead ~= "`") or final then
      j.head_done = true
    else
      return -- could still become an opening fence
    end
  end
  local out, hold = j.pending, ""
  if j.fenced then
    if final then
      out = out:gsub("[ \t]*```[ \t]*\n?$", "")
    else
      local cut = out:find("\n?[ \t]*`*[ \t]*\n?$")
      if cut then out, hold = out:sub(1, cut - 1), out:sub(cut) end
    end
  end
  if j.before then
    local rest = join_start(j.before, out, final)
    if not rest then return end -- j.pending still has it all
    out, j.before = rest, nil
  end
  j.pending = hold
  insert(j, out)
end

-- The model may finish the line by writing out the text after the cursor too,
-- which is still there. Remove that copy from the end of the reply.
local function trim_after(j)
  if not (j.after and j.after:match("%S") and j.changed and vim.api.nvim_buf_is_valid(j.buf)) then return end
  local pos = vim.api.nvim_buf_get_extmark_by_id(j.buf, ns, j.mark, {})
  if #pos == 0 then return end
  local line = vim.api.nvim_buf_get_lines(j.buf, pos[1], pos[1] + 1, false)[1]
  local from = pos[2] - #j.after
  -- Only within the last line of what was inserted, never in the text before it.
  local min = pos[1] == j.row and j.col or 0
  if from < min or line:sub(from + 1, pos[2]) ~= j.after or line:sub(pos[2] + 1) ~= j.after then return end
  vim.api.nvim_buf_call(j.buf, function()
    pcall(vim.cmd.undojoin)
    vim.api.nvim_buf_set_text(j.buf, pos[1], from, pos[1], pos[2], {})
  end)
end

-- Send the request and stream the reply in at (row, col), 0-based.
-- With an end position, that range is replaced.
local function start(buf, system, user, row, col, erow, ecol, linewise, indent, before, after)
  local cfg = M.config
  local messages = {
    { role = "system", content = system },
    { role = "user", content = user },
  }
  if before and cfg.prefill then
    table.insert(messages, { role = "assistant", content = (before:gsub("%s+$", "")) })
  end
  local body = vim.json.encode(vim.tbl_deep_extend("force", {
    model = cfg.model,
    messages = messages,
    stream = true,
    max_tokens = cfg.max_tokens,
    temperature = cfg.temperature,
  }, cfg.extra_body or {}))

  local j = {
    buf = buf,
    row = row,
    col = col,
    mark = vim.api.nvim_buf_set_extmark(buf, ns, row, col, { right_gravity = true }),
    endmark = erow and vim.api.nvim_buf_set_extmark(buf, ns, erow, ecol, { right_gravity = true }) or nil,
    linewise = linewise,
    indent = indent, -- length of the whitespace-only line's indentation, if any
    before = before, -- text the reply continues, until its start has been handled
    after = after, -- rest of the line after the cursor
    chunks = 0,
    t0 = vim.uv.hrtime(),
    partial = "", -- incomplete line carried over between stdout reads
    pending = "", -- reply text held back by the fence filter
    errtext = "",
  }
  job = j
  vim.keymap.set("n", "<Esc>", M.stop, { buffer = buf, desc = "Stop llama generation" })
  notify("generating… (Esc to stop)")

  local function on_line(l)
    local data = l:match("^data: (.*)")
    if not data then
      if l ~= "" then j.errtext = j.errtext .. l end -- non-SSE reply = error JSON
      return
    end
    if data == "[DONE]" then return end
    local ok, msg = pcall(vim.json.decode, data)
    local delta = ok and msg.choices and msg.choices[1] and msg.choices[1].delta
    local text = delta and delta.content
    if type(text) == "string" then
      vim.schedule(function() feed(j, text) end)
    end
  end

  j.proc = vim.system(
    { "curl", "-sS", "-N", cfg.url, "-H", "Content-Type: application/json", "--data-binary", "@-" },
    {
      stdin = body,
      stdout = function(_, chunk)
        if not chunk or j.cancelled then return end
        local data = j.partial .. chunk
        local last = 1
        for l, nxt in data:gmatch("([^\n]*)\n()") do
          on_line(l)
          last = nxt
        end
        j.partial = data:sub(last)
      end,
    },
    function(res)
      vim.schedule(function()
        if j.cancelled or job ~= j then return end
        if j.partial ~= "" then on_line(j.partial) end
        feed(j, "", true) -- flush what the fence filter held back
        trim_after(j)
        if res.code ~= 0 then
          M.finish("curl failed: " .. vim.trim(res.stderr or ""))
        elseif j.errtext ~= "" then
          M.finish("server error: " .. j.errtext)
        else
          M.finish("done")
        end
      end)
    end
  )
end

-- The end of the text before the cursor (whole words, up to about 60 bytes), or
-- nil if it's blank. It's sent as the start of the model's own reply, for the
-- model to continue. Otherwise models tend to repeat it, and they hardly ever
-- start a reply with a space or line break, even if one is needed there
-- ("Dear" -> "DearMartin").
local function line_start(text)
  text = text:match("^%s*(.*)$")
  if text == "" then return nil end
  return #text > 60 and text:sub(-60):match("%s(%S.*)$") or text
end

-- Normal mode: insert at the cursor.
function M.insert_at_cursor()
  if job then return notify("already generating (Esc to stop)", vim.log.levels.WARN) end
  local buf = vim.api.nvim_get_current_buf()
  local row, col = unpack(vim.api.nvim_win_get_cursor(0)) -- row 1-based, col 0-based bytes
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local line = lines[row]
  -- On a blank or whitespace-only line, write after the indentation. (In normal
  -- mode the cursor sits *on* a character, so it can't get past the last space.)
  local indent
  if line:match("^%s*$") then
    col = #line
    indent = #line > 0 and #line or nil
  elseif col + vim.fn.matchend(line:sub(col + 1), ".") >= #line then
    -- Likewise on the last character (where Esc leaves the cursor after typing
    -- at the end of a line): continue after it, not in front of it.
    col = #line
  end
  local before, after = line:sub(1, col), line:sub(col + 1)
  lines[row] = before .. CURSOR .. after
  local user = file_header(buf) .. table.concat(lines, "\n")
  start(buf, M.config.insert_prompt, user, row - 1, col, nil, nil, false, indent, line_start(before), after)
end

-- Visual mode: ask for an instruction, then replace the selection.
function M.replace_selection()
  local mode = vim.fn.mode()
  local buf = vim.api.nvim_get_current_buf()
  local region = vim.fn.getregionpos(vim.fn.getpos("v"), vim.fn.getpos("."), { type = mode })
  vim.cmd("normal! \27") -- leave visual mode
  if job then return notify("already generating (Esc to stop)", vim.log.levels.WARN) end
  if mode == "\22" then return notify("block selections aren't supported; use v or V", vim.log.levels.WARN) end

  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  -- getregionpos: 1-based rows, 1-based inclusive byte columns.
  local srow, scol = region[1][1][2], region[1][1][3] - 1
  local erow, ecol = region[#region][2][2], region[#region][2][3]
  local linewise = mode == "V"
  if linewise then
    scol, ecol = 0, #lines[erow]
  else
    scol = math.min(math.max(scol, 0), #lines[srow])
    ecol = math.min(ecol, #lines[erow])
  end

  vim.ui.input({ prompt = "llama (empty = guess): " }, function(instruction)
    if instruction == nil then return end -- input cancelled with Esc
    local marked = vim.deepcopy(lines)
    marked[erow] = marked[erow]:sub(1, ecol) .. SEL_END .. marked[erow]:sub(ecol + 1)
    marked[srow] = marked[srow]:sub(1, scol) .. SEL_START .. marked[srow]:sub(scol + 1)
    local user = file_header(buf) .. table.concat(marked, "\n") .. "\n\n"
    local selected = table.concat(vim.api.nvim_buf_get_text(buf, srow - 1, scol, erow - 1, ecol, {}), "\n")
    user = user .. "The selected text" .. (linewise and " (whole lines)" or "") .. " is exactly:\n" ..
      SEL_START .. selected .. SEL_END .. "\n\n"
    if not linewise then
      -- Mid-line selections: spell out the words that stay on either side, which
      -- the model otherwise tends to repeat or contradict.
      local before = lines[srow]:sub(1, scol)
      local after = lines[erow]:sub(ecol + 1)
      user = user .. string.format(
        "Unchanged text right before the selection, on the same line: %q\n" ..
        "Unchanged text right after the selection, on the same line: %q\n" ..
        "Your output goes between these two, so before + output + after must read correctly. " ..
        "Don't start your output with words that are already at the end of the text before.\n\n",
        before, after)
    end
    if vim.trim(instruction) ~= "" then
      user = user .. "Instruction for the selection: " .. instruction
    else
      user = user .. "No instruction given: work out what to do with the selection."
    end
    start(buf, M.config.replace_prompt, user, srow - 1, scol, erow - 1, ecol, linewise)
  end)
end

-- Configuration --------------------------------------------------------------

M.defaults = {
  -- OpenAI-compatible chat endpoint (llama-server's default port is 8080)
  url = "http://127.0.0.1:8080/v1/chat/completions",
  -- Model name to send; llama-server ignores it, other servers may need it
  model = nil,
  -- Key for both modes; false = don't map anything (call the functions yourself)
  keymap = ",c",
  -- Cap on the length of a reply, in tokens
  max_tokens = 2048,
  -- Sampling temperature; low keeps code accurate (nil = the server's default,
  -- which for llama-server comes from the model and is often 0.7-1.0)
  temperature = 0.3,
  -- Merged into every request body. The default turns off "thinking" for
  -- models whose chat template supports it (Qwen 3/4 and others); set to {}
  -- for servers that reject unknown fields.
  extra_body = { chat_template_kwargs = { enable_thinking = false } },
  -- With text before the cursor on the same line, send it as the start of the
  -- model's reply, so the model carries on from it. Set to false for servers
  -- that reject a conversation ending in an assistant message.
  prefill = true,
  -- System prompts for the two modes
  insert_prompt = INSERT_PROMPT,
  replace_prompt = REPLACE_PROMPT,
}

M.config = vim.deepcopy(M.defaults)

function M.setup(opts)
  M.config = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), opts or {})
  if opts and opts.extra_body then M.config.extra_body = opts.extra_body end -- replace, don't merge
  if M._mapped then
    pcall(vim.keymap.del, "n", M._mapped)
    pcall(vim.keymap.del, "x", M._mapped)
    M._mapped = nil
  end
  local key = M.config.keymap
  if key then
    vim.keymap.set("n", key, M.insert_at_cursor, { desc = "llama: write at cursor" })
    vim.keymap.set("x", key, M.replace_selection, { desc = "llama: replace selection" })
    M._mapped = key
  end
  M._configured = true
end

return M
