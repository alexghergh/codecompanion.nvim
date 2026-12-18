local h = require("tests.helpers")
local child = MiniTest.new_child_neovim()
local T = MiniTest.new_set()

for _, layout in ipairs({ "buffer", "split" }) do
  local prompt = MiniTest.new_set({
    hooks = {
      pre_case = function()
        h.child_start(child)
        child.lua([[
          h = require("tests.helpers")
          chat = h.setup_chat_buffer({ display = { chat = { input = { layout = ... } } } })
        ]], { layout })
      end,
      post_case = function()
        child.lua([[h.teardown_chat_buffer()]])
      end,
      post_once = child.stop,
    },
  })
  T[layout] = prompt

  prompt["ignores context and whitespace but counts a Markdown heading"] = function()
    child.lua([[
      chat.context:add({ id = "<buf>foo.lua</buf>", source = "test" })
      chat.prompt:add({ content = "   " })
    ]])
    h.eq(false, child.lua_get([[chat.prompt:has_draft()]]))
    child.lua([[chat.prompt:add({ content = "## Requirements" })]])
    h.eq(true, child.lua_get([[chat.prompt:has_draft()]]))
  end

  prompt["ignores past messages but counts a new blockquote"] = function()
    child.lua([[
      chat.prompt:add({ content = "First question" })
      h.send_to_llm(chat, "First answer")
    ]])
    h.eq(false, child.lua_get([[chat.prompt:has_draft()]]))
    child.lua([[chat.prompt:add({ content = "> A quote" })]])
    h.eq(true, child.lua_get([[chat.prompt:has_draft()]]))
  end

  prompt["keeps a heading that matches the user role in the first message"] = function()
    local message = "## foo\nKeep this heading"
    child.lua([[
      chat.prompt:add({ content = ... })
      chat:submit()
    ]], { message })
    h.eq(message, child.lua_get([[chat.messages[#chat.messages].content]]))
  end

  prompt["keeps a Markdown heading and the text below it in a follow-up"] = function()
    local message = "Check this\n\n## Constraints\nDo not push."
    child.lua([[
      chat.prompt:add({ content = "First question" })
      h.send_to_llm(chat, "First answer")
      chat.prompt:add({ content = ... })
      chat:submit()
    ]], { message })
    h.eq(message, child.lua_get([[chat.messages[#chat.messages].content]]))
  end

  prompt["detects and submits the next draft after cancelling before the first reply"] = function()
    local result = child.lua([[
      chat.prompt:add({ content = "First question" })
      chat:submit()
      chat:stop()
      assert(vim.wait(1000, function() return not chat._turn_in_progress end))

      chat.prompt:add({ content = "Second question" })
      local draft = chat.prompt:has_draft()
      chat:submit()
      return { draft = draft, submitted = chat.messages[#chat.messages].content }
    ]])
    h.eq({ draft = true, submitted = "Second question" }, result)
  end

  prompt["shows session usage when available and falls back to the token formatter"] = function()
    local result = child.lua([[
      local display = require("codecompanion.config").display.chat
      display.token_count = function(tokens, adapter)
        return adapter.name .. " " .. tokens
      end
      display.usage = function(current)
        assert(current == chat)
        return current.usage.used .. "/" .. current.usage.size
      end

      local function render()
        chat:add_buf_message({ role = "llm", content = "Done" })
        chat:ready_for_input()
        local ns = vim.api.nvim_get_namespaces()["CodeCompanion-tokens"]
        local marks = vim.api.nvim_buf_get_extmarks(chat.bufnr, ns, 0, -1, { details = true })
        return marks[1][4].virt_text[1][1]
      end

      chat.tokens = 75
      local http = render()
      chat.adapter = require("tests.config").adapters.acp.test_acp
      chat.ui.adapter = chat.adapter
      chat.usage = { used = 75, size = 100 }
      local acp = render()
      display.usage = nil
      return { http, acp, render() }
    ]])
    h.eq({ "test_adapter 75", "75/100", "test_acp 75" }, result)
  end

  prompt["counts a queued message only until it is sent"] = function()
    local result = child.lua([[
      chat.prompt:add({ content = "First question" })
      local queued
      h.send_to_llm(chat, "First answer", function()
        chat:btw("Check the tests too")
        queued = chat.prompt:has_draft()
      end)
      return { queued = queued, sent = chat.prompt:has_draft() }
    ]])
    h.eq({ queued = true, sent = false }, result)
  end
end

return T
