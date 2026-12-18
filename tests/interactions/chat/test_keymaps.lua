local h = require("tests.helpers")
local child = MiniTest.new_child_neovim()
local T = MiniTest.new_set({
  hooks = {
    pre_case = function()
      h.child_start(child)
      child.lua([[
        h = require("tests.helpers")
        local events = {}
        function record_cancel()
          table.insert(events, "cancel")
        end
        function close_chat(answer, mode)
          vim.fn.confirm = function(_, _, default)
            table.insert(events, "confirm")
            return answer or default
          end
          vim.api.nvim_create_autocmd("BufWipeout", {
            buffer = chat.bufnr,
            callback = function() table.insert(events, "close") end,
          })
          vim.fn.maparg("<C-c>", mode or "n", false, true).callback()
          return events
        end
      ]])
    end,
    post_once = child.stop,
  },
})

T["Close"] = MiniTest.new_set()

T["Close"]["closes an idle chat without asking"] = function()
  child.lua([[chat = h.setup_chat_buffer()]])
  h.eq({ "close" }, child.lua_get([[close_chat()]]))
end

T["Close"]["keeps an unsent draft by default"] = function()
  local events = child.lua([[
    chat = h.setup_chat_buffer()
    chat.prompt:add({ content = "## Requirements" })
    return close_chat()
  ]])
  h.eq({ "confirm" }, events)
  h.eq("## Requirements", child.lua_get("vim.api.nvim_buf_get_lines(chat.bufnr, -2, -1, false)[1]"))
end

T["Close"]["keeps the active request, queued message and split draft when declined"] = function()
  local events = child.lua([[
    chat = h.setup_chat_buffer({ display = { chat = { input = { layout = "split" } } } })
    chat.prompt:add({ content = "First" })
    chat:submit()
    chat.prompt:add({ content = "Queued" })
    chat:submit()
    chat.prompt:add({ content = "Still typing" })
    return close_chat(2, "i")
  ]])
  h.eq({ "confirm" }, events)
  h.eq(true, child.lua_get([[chat.current_request ~= nil]]))
  h.eq("Queued", child.lua_get([[chat._btw]]))
  h.eq("Still typing", child.lua_get([[chat.ui.input:get_prompt()]]))
end

T["Close"]["cancels a request before closing when confirmed"] = function()
  local events = child.lua([[
    chat = h.setup_chat_buffer()
    chat.current_request = { cancel = record_cancel }
    return close_chat(1)
  ]])
  h.eq({ "confirm", "cancel", "close" }, events)
end

T["Close"]["cancels an HTTP tool between requests when confirmed"] = function()
  local events = child.lua([[
    chat = h.setup_chat_buffer()
    chat._turn_in_progress = true
    chat.tool_orchestrator = { cancel = record_cancel }
    return close_chat(1)
  ]])
  h.eq({ "confirm", "cancel", "close" }, events)
end

T["Close"]["ACP"] = MiniTest.new_set({
  hooks = {
    pre_case = function()
      child.lua([[
        chat = h.setup_chat_buffer()
        chat.adapter = require("tests.config").adapters.acp.test_acp
        local connection = require("codecompanion.acp").new({
          adapter = chat.adapter,
          chat = chat,
          session_id = "parent",
        })
        disconnected = false
        chat.acp_connection = connection
        function connection:disconnect()
          disconnected = true
        end
        function connection:send_notification(method, params)
          notification = { method, params.sessionId }
          record_cancel()
        end
        function announce(id, opts)
          connection.subagents:handle_session_update({
            session_id = opts.parent or "parent",
            is_replayed = opts.replayed,
            update = {
              sessionUpdate = "subagent_update",
              sessionId = id,
              state = { state = opts.state },
              capabilities = opts.cancellable and { cancel = {} } or {},
            },
          })
        end
      ]])
    end,
  },
})

T["Close"]["ACP"]["leaves a background subagent running when declined"] = function()
  child.lua([[announce("child", { state = "running", cancellable = true })]])
  h.eq({ "confirm" }, child.lua_get([[close_chat(2)]]))
  h.eq(false, child.lua_get([[disconnected]]))
end

T["Close"]["ACP"]["cancels a running descendant after its parent finishes"] = function()
  local events = child.lua([[
    announce("child", { state = "idle", cancellable = true })
    announce("worker", { parent = "child", state = "running", cancellable = true })
    return close_chat(1)
  ]])
  h.eq({ "confirm", "cancel", "close" }, events)
  h.eq({ "session/cancel", "worker" }, child.lua_get([[notification]]))
  h.eq(true, child.lua_get([[disconnected]]))
end

T["Close"]["ACP"]["asks once before cancelling both the parent request and its child"] = function()
  local events = child.lua([[
    chat.current_request = { cancel = record_cancel }
    announce("child", { state = "running", cancellable = true })
    return close_chat(1)
  ]])
  h.eq({ "confirm", "cancel", "cancel", "close" }, events)
  h.eq({ "session/cancel", "child" }, child.lua_get([[notification]]))
end

T["Close"]["ACP"]["asks before closing even when the subagent cannot be cancelled"] = function()
  child.lua([[announce("child", { state = "running" })]])
  h.eq({ "confirm", "close" }, child.lua_get([[close_chat(1)]]))
end

T["Close"]["ACP"]["ignores idle and replayed subagents"] = function()
  local events = child.lua([[
    announce("idle", { state = "idle", cancellable = true })
    announce("past", { state = "running", cancellable = true, replayed = true })
    return close_chat()
  ]])
  h.eq({ "close" }, events)
end

return T
