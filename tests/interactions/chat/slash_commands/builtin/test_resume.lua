local h = require("tests.helpers")
local child = MiniTest.new_child_neovim()

local T = MiniTest.new_set({
  hooks = {
    pre_case = function()
      h.child_start(child)
      child.lua([[
        local h = require("tests.helpers")
        local resume = require("codecompanion.interactions.chat.slash_commands.builtin.resume")
        function pick_session(opts)
          local chat = opts.chat or h.setup_chat_buffer()
          local result = {}
          local connection = {}
          function connection:session_list(request)
            result.filter = request.cwd
            return {
              { sessionId = "one", title = "Review", cwd = "/work/first" },
              { sessionId = "two", title = "Review", cwd = "/work/second" },
            }
          end
          function connection:can_load_session()
            return true
          end
          function connection:load_session(id, request)
            result.id = id
            result.cwd = request.cwd
            return false
          end
          vim.ui.select = function(items, _, choose)
            result.items = items
            if opts.before_choice then
              opts.before_choice()
            end
            choose(items[2], 2)
          end
          chat.acp_connection = connection
          resume.new({ Chat = chat, config = { opts = opts.config } }):execute()
          vim.wait(1000, function() return result.items ~= nil end)
          return result
        end

        function start_http_resume(chat)
          local on_restored
          require("codecompanion.interactions.chat.sessions").select = function(opts)
            on_restored = opts.on_restored
          end
          resume.new({ Chat = chat, config = {} }):execute()
          return on_restored
        end
      ]])
    end,
    post_once = child.stop,
  },
})

T["Resume"] = MiniTest.new_set()

T["Resume"]["distinguishes matching titles and loads the selected session in its own directory"] = function()
  local result = child.lua([[return pick_session({ config = { cwd = false, restore_cwd = "session" } })]])
  h.eq(false, result.filter)
  h.expect_contains("first", result.items[1])
  h.expect_contains("second", result.items[2])
  h.eq("two", result.id)
  h.eq("/work/second", result.cwd)
end

T["Resume"]["can list and load in different directories"] = function()
  local result = child.lua([[
    return pick_session({ config = { cwd = "/work/second", restore_cwd = "/other/project" } })
  ]])
  h.eq("/work/second", result.filter)
  h.eq("/other/project", result.cwd)
end

T["Resume"]["closes an empty HTTP chat after restoring another session"] = function()
  local open = child.lua([[
    local chat = require("tests.helpers").setup_chat_buffer()
    local on_restored = start_http_resume(chat)
    on_restored()
    return vim.api.nvim_buf_is_valid(chat.bufnr)
  ]])
  h.eq(false, open)
end

for _, layout in ipairs({ "buffer", "split" }) do
  local cases = MiniTest.new_set({
    hooks = {
      pre_case = function()
        child.lua([[
          chat = require("tests.helpers").setup_chat_buffer({ display = { chat = { input = { layout = ... } } } })
          vim.fn.confirm = function() return 2 end
        ]], { layout })
      end,
    },
  })
  T["Resume"][layout] = cases

  cases["keeps the original HTTP chat if a draft appears during selection"] = function()
    local open = child.lua([[
      local on_restored = start_http_resume(chat)
      chat.prompt:add({ content = "## Draft" })
      on_restored()
      return vim.api.nvim_buf_is_valid(chat.bufnr)
    ]])
    h.eq(true, open)
  end

  cases["does not load an ACP session over an existing draft"] = function()
    local result = child.lua([[
      chat.prompt:add({ content = "> A quote" })
      return pick_session({ chat = chat })
    ]])
    h.eq(nil, result.id)
  end

  cases["checks for new text before loading the selected ACP session"] = function()
    local result = child.lua([[
      return pick_session({
        chat = chat,
        before_choice = function() chat.prompt:add({ content = "Still typing" }) end,
      })
    ]])
    h.eq(2, #result.items)
    h.eq(nil, result.id)
  end
end

return T
