local h = require("tests.helpers")
local child = MiniTest.new_child_neovim()

local T = MiniTest.new_set({
  hooks = {
    pre_case = function()
      h.child_start(child)
      child.lua([[
        local resume = require("codecompanion.interactions.chat.slash_commands.builtin.resume")
        function pick_session(opts)
          local result = {}
          local connection = {}
          function connection:session_list(request)
            result.filter = request.cwd
            return {
              { sessionId = "one", title = "Review", cwd = "/work/first" },
              { sessionId = "two", title = "Review", cwd = "/work/second" },
            }
          end
          function connection:load_session(id, request)
            result.id = id
            result.cwd = request.cwd
            return false
          end
          vim.ui.select = function(items, _, choose)
            result.items = items
            choose(items[2], 2)
          end
          local chat = { cycle = 1, acp_connection = connection }
          resume.new({ Chat = chat, config = { opts = opts } }):execute()
          vim.wait(1000, function() return result.items ~= nil end)
          return result
        end
      ]])
    end,
    post_once = child.stop,
  },
})

T["Resume"] = MiniTest.new_set()

T["Resume"]["distinguishes matching titles and loads the selected session in its own directory"] = function()
  local result = child.lua([[return pick_session({ cwd = false, restore_cwd = "session" })]])
  h.eq(false, result.filter)
  h.expect_contains("first", result.items[1])
  h.expect_contains("second", result.items[2])
  h.eq("two", result.id)
  h.eq("/work/second", result.cwd)
end

T["Resume"]["can list and load in different directories"] = function()
  local result = child.lua([[return pick_session({ cwd = "/work/second", restore_cwd = "/other/project" })]])
  h.eq("/work/second", result.filter)
  h.eq("/other/project", result.cwd)
end

return T
