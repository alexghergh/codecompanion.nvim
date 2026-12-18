local async = require("codecompanion.utils.async")
local config = require("codecompanion.config")
local sessions = require("codecompanion.interactions.chat.sessions")
local utils = require("codecompanion.utils")

---@class CodeCompanion.SlashCommand.Resume: CodeCompanion.SlashCommand
local SlashCommand = {}

---@param args CodeCompanion.SlashCommand
function SlashCommand.new(args)
  local self = setmetatable({
    Chat = args.Chat,
    config = args.config,
    context = args.context,
  }, { __index = SlashCommand })

  return self
end

---Is the slash command enabled?
---@param chat CodeCompanion.Chat
---@return boolean,string
function SlashCommand.enabled(chat)
  -- HTTP chats resume from the sessions we persist ourselves
  if not chat.acp_connection then
    return true, ""
  end

  if not chat.acp_connection:can_list_sessions() then
    return false, "This agent does not support listing sessions"
  end

  if not chat.acp_connection:can_load_session() then
    return false, "This agent does not support loading sessions"
  end

  return true, ""
end

---Format a session for display in the picker
---@param session table SessionInfo
---@param opts { show_cwd: boolean }
---@return string
local function format_session(session, opts)
  local parts = {}

  if session.updatedAt then
    local ts = utils.timestamp_from_iso(session.updatedAt)
    if ts then
      table.insert(parts, "(" .. utils.make_relative(ts) .. ")")
    end
  end

  if opts.show_cwd and type(session.cwd) == "string" and session.cwd ~= "" then
    table.insert(parts, "[" .. vim.fn.pathshorten(vim.fn.fnamemodify(session.cwd, ":~")) .. "]")
  end

  if session.title then
    table.insert(parts, vim.trim(session.title:gsub("%s+", " ")))
  else
    table.insert(parts, session.sessionId)
  end

  return table.concat(parts, " ")
end

---@param chat CodeCompanion.Chat
---@return boolean
local function has_user_messages(chat)
  return vim.iter(chat.messages):any(function(message)
    return message.role == config.constants.USER_ROLE and message.content ~= ""
  end)
end

---@param chat CodeCompanion.Chat
---@param opts { session: table, restore_cwd?: string }
---@return nil
local function load_session(chat, opts)
  local selected = opts.session
  local cwd = opts.restore_cwd
  if cwd == "current" then
    cwd = nil
  elseif cwd == "session" then
    cwd = selected.cwd
    if type(cwd) ~= "string" or cwd == "" then
      return utils.notify("The agent did not report a session directory", vim.log.levels.ERROR)
    end
  end
  if cwd and vim.fn.isabsolutepath(cwd) == 0 then
    return utils.notify("The restore directory must be an absolute path", vim.log.levels.ERROR)
  end

  local updates = {}
  local ok = chat.acp_connection:load_session(selected.sessionId, {
    cwd = cwd,
    on_session_update = function(update, opts)
      table.insert(updates, { update = update, session_id = opts and opts.session_id })
    end,
  })

  if ok then
    local acp_commands = require("codecompanion.interactions.chat.acp.commands")
    acp_commands.link_buffer_to_session(chat.bufnr, chat.acp_connection.session_id)

    require("codecompanion.interactions.chat.acp.render").restore_session(chat, updates)

    if selected.title then
      chat:set_title(selected.title)
    end

    utils.fire("ACPChatRestored", {
      bufnr = chat.bufnr,
      id = chat.id,
      session_id = chat.acp_connection.session_id,
      title = chat.title,
    })

    utils.notify("Resumed session: " .. (selected.title or selected.sessionId), vim.log.levels.INFO)
  else
    utils.notify("Failed to load session", vim.log.levels.ERROR)
  end
end

---@param chat CodeCompanion.Chat
---@param opts { sessions: table[], show_cwd: boolean, restore_cwd?: string }
---@return nil
local function pick_session(chat, opts)
  local choices = vim.tbl_map(function(session)
    return format_session(session, opts)
  end, opts.sessions)

  vim.ui.select(choices, {
    prompt = opts.show_cwd and "Resume Session (all directories)" or "Resume Session",
    kind = "codecompanion.nvim",
  }, function(_, idx)
    if not idx then
      return
    end

    if chat.current_request then
      return utils.notify("A session can't be resumed while a request is in progress", vim.log.levels.WARN)
    end

    if chat.prompt:has_draft() and vim.fn.confirm("Discard unsent text and resume this session?", "&Yes\n&No", 2) ~= 1 then
      return
    end

    load_session(chat, { session = opts.sessions[idx], restore_cwd = opts.restore_cwd })
  end)
end

---Execute the slash command
---@return nil
function SlashCommand:execute()
  local Chat = self.Chat

  if not Chat.acp_connection then
    return sessions.select({
      on_restored = function()
        if not has_user_messages(Chat) and not Chat.prompt:has_draft() then
          Chat:close()
        end
      end,
    })
  end

  if Chat.cycle > 1 then
    return utils.notify("The /resume command must be called before submitting any messages", vim.log.levels.WARN)
  end

  local opts = self.config.opts or {}
  if opts.cwd and vim.fn.isabsolutepath(opts.cwd) == 0 then
    return utils.notify("The session filter must be an absolute path", vim.log.levels.ERROR)
  end

  -- Inside a coroutine the connection yields for the agent's reply, rather than blocking the editor
  async.sync(function()
    local listed = Chat.acp_connection:session_list({
      cwd = opts.cwd,
      max_sessions = opts.max_sessions,
    })

    if #listed == 0 then
      return utils.notify("No previous sessions found", vim.log.levels.INFO)
    end

    -- Scheduled so the load runs outside this coroutine and blocks, keeping the user from submitting over it
    vim.schedule(function()
      pick_session(Chat, { sessions = listed, show_cwd = opts.cwd == false, restore_cwd = opts.restore_cwd })
    end)
  end)()
end

return SlashCommand
