# llama-nvim-comma-c

Press `,c` in Neovim and a local LLM writes into your buffer.

- **Normal mode:** the model writes at the cursor, working out from
  context what belongs there. Cursor in a function stub → it writes the
  function. Cursor at the top of an email → it drafts a reply. Under an empty
  heading → it writes the section.
- **Visual mode:** the model replaces the selection. You're asked for an
  instruction (`add type hints`, `make this more polite`, …). Leave it empty
  and the model guesses: a comment becomes code, code gets fixed, a draft
  gets rewritten.

The whole buffer is sent as context, the reply **streams into the buffer**
as it is generated, **`Esc` stops it immediately**, and **one `u` undoes
it**. It's a single Lua module with no dependencies besides `curl`. It talks
to [llama.cpp](https://github.com/ggml-org/llama.cpp)'s `llama-server`, or
any other OpenAI-compatible `/v1/chat/completions` endpoint.

## Requirements

- Neovim 0.10 or later
- `curl`
- An OpenAI-compatible server. By default it expects `llama-server` on
  `http://127.0.0.1:8080`, for example:

  ```sh
  llama-server -m model.gguf -ngl 99 -c 32768 --host 127.0.0.1 --port 8080
  ```

  Any instruction-tuned chat model works. It was developed with
  Qwen4-35B-A3B.

## Installation

**vim.pack** (built into Neovim 0.12+), in `init.lua`:

```lua
vim.pack.add({ "https://github.com/sieste/llama-nvim-comma-c" })
```

**lazy.nvim:**

```lua
{
  "sieste/llama-nvim-comma-c",
  main = "llama_comma_c",
  opts = {}, -- see Configuration
}
```

**Without a plugin manager:**

```sh
git clone https://github.com/sieste/llama-nvim-comma-c \
  ~/.local/share/nvim/site/pack/plugins/start/llama-nvim-comma-c
```

The `,c` mappings are set up automatically, so there's no need to call
`setup()` unless you want to change something. Then check everything with:

```vim
:checkhealth llama_comma_c
```

## Usage

| Key | Does |
|---|---|
| `,c` in normal mode | write at the cursor |
| `,c` in visual mode (`v` or `V`) | replace the selection; prompts for an optional instruction |
| `Esc` in the instruction prompt | cancel |
| `Esc` in normal mode while generating | stop generation (the request is cancelled on the server too) |
| `u` | undo the whole insert or replacement in one step |

Notes:

- In normal mode, text goes *before* the character under the cursor. With
  the cursor on the last character of a line, it goes at the end of the line,
  so you can type `Dear `, press `Esc` and then `,c` to continue. On a blank
  or whitespace-only line it goes after the indentation.
- In visual mode, the selection is only deleted when the first text
  arrives, so stopping early leaves it untouched. Block selections
  (`Ctrl-v`) aren't supported.
- The whole buffer goes into every request, so very large files can exceed
  the model's context.
- The model is told to output only the text to insert. If it wraps code in
  a markdown fence anyway, the fence is stripped.
- Because of the `,c` mapping, Vim's `,` (repeat the last `f`/`t`
  backwards) waits for `timeoutlen` before running. Pick another key in
  `setup()` if that bothers you.

## Configuration

Call `setup()` only to change the defaults. Every field is optional:

```lua
require("llama_comma_c").setup({
  -- OpenAI-compatible chat endpoint
  url = "http://127.0.0.1:8080/v1/chat/completions",
  -- Model name to send; llama-server ignores it, other servers may need it
  model = nil,
  -- Key for both modes; false = no mappings
  keymap = ",c",
  -- Cap on the length of a reply, in tokens
  max_tokens = 2048,
  -- Sampling temperature; low keeps code accurate. nil = the server's
  -- default, which llama-server takes from the model (often 0.7-1.0)
  temperature = 0.3,
  -- Merged into every request body. The default turns off "thinking" for
  -- models whose chat template supports it (e.g. Qwen). Use {} for servers
  -- that reject unknown fields.
  extra_body = { chat_template_kwargs = { enable_thinking = false } },
  -- With text before the cursor on the same line, send it as the start of the
  -- model's reply, so the model carries on from it. Use false for servers that
  -- reject a conversation ending in an assistant message.
  prefill = true,
  -- insert_prompt = "...", replace_prompt = "...",  -- the two system prompts
})
```

With `keymap = false`, map the functions yourself:

```lua
local llama = require("llama_comma_c")
vim.keymap.set("n", "<leader>l", llama.insert_at_cursor)
vim.keymap.set("x", "<leader>l", llama.replace_selection)
vim.keymap.set("n", "<leader>L", llama.stop)
```

## How it works

1. The buffer is sent with a marker at the cursor (`<<<CURSOR>>>`) or
   around the selection (`<<<SELECTION>>>…<<<END>>>`), plus the file name
   and filetype. A system prompt explains what to write there.
2. For mid-line selections, the text just before and after the selection
   is spelled out separately as well. Without that, models tend to repeat
   it. In normal mode, text before the cursor on the same line is sent as
   the start of the model's own reply, so that it carries on from there
   with the right space or line break (`prefill` in the configuration).
3. The request goes out with `curl` and `"stream": true`. Each streamed
   piece is inserted at an extmark that moves along behind the text, so
   your other edits don't throw it off.
4. All the inserts are joined into one undo step.

## License

MIT, see [LICENSE](LICENSE).
