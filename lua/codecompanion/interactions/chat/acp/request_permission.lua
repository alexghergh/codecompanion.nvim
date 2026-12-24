local log = require("codecompanion.utils.log")

local approvals = require("codecompanion.interactions.chat.tools.approvals")
local formatter = require("codecompanion.interactions.chat.acp.formatters")
local labels = require("codecompanion.interactions.chat.tools.labels")
local subagent_summary = require("codecompanion.interactions.chat.acp.subagents.summary")
local tool_calls = require("codecompanion.interactions.chat.ui.tool_calls")

local fmt = string.format

---Ref: https://agentclientprotocol.com/protocol/schema#permissionoptionkind
local ACP_OPTIONS = {
  allow_once = { label = labels.accept, keymap = "accept" },
  allow_always = { label = labels.always_accept, keymap = "always_accept" },
  reject_once = { label = labels.reject, keymap = "reject" },
  reject_always = { label = labels.reject_always },
}

---Ref: https://agentclientprotocol.com/protocol/schema#toolkind
local AUTO_APPROVED_KINDS = { edit = true, fetch = true, read = true, search = true }

local SHELLS = {
  ["bash"] = true,
  ["sh"] = true,
  ["zsh"] = true,
  ["/bin/bash"] = true,
  ["/bin/sh"] = true,
  ["/bin/zsh"] = true,
  ["/usr/bin/bash"] = true,
  ["/usr/bin/sh"] = true,
  ["/usr/bin/zsh"] = true,
}

local M = {}

---Find the first reject option from the request options
---@param opts table
---@return string|nil optionId
local function find_reject_option(opts)
  for _, opt in ipairs(opts or {}) do
    if opt.kind:find("^reject", 1, true) then
      return opt.optionId
    end
  end
  return nil
end

---Build a map of kind -> optionId for easy lookup
---@param opts table
---@return table<string, string> kind -> optionId
local function build_kind_map(opts)
  local map = {}
  for _, opt in ipairs(opts or {}) do
    if type(opt.kind) == "string" and type(opt.optionId) == "string" then
      map[opt.kind] = opt.optionId
    end
  end
  return map
end

---Get the shared keymap key for an ACP option kind
---@param opts { kind: string, keys: table }
---@return string|nil
local function key_for_kind(opts)
  local opt = ACP_OPTIONS[opts.kind]
  if opt and opt.keymap and opts.keys[opt.keymap] then
    return opts.keys[opt.keymap]
  end
  return nil
end

---Build the banner displayed in the diff window winbar
---@param opts { kind_map: table<string, string>, keys: table }
---@return string
local function build_banner(opts)
  local keys = opts.keys
  local parts = {}
  local sorted_kinds = vim.tbl_keys(opts.kind_map)
  table.sort(sorted_kinds)

  for _, kind in ipairs(sorted_kinds) do
    local lhs = key_for_kind({ kind = kind, keys = keys })
    if lhs then
      local label = (ACP_OPTIONS[kind] and ACP_OPTIONS[kind].label) or kind:gsub("_", " ")
      table.insert(parts, fmt("%s %s", lhs, label))
    end
  end

  table.insert(parts, fmt("%s/%s Next/Prev", keys.next_hunk, keys.previous_hunk))
  table.insert(parts, "q Close")

  return table.concat(parts, " | ")
end

---Collect the edits that have text to preview
---@param tool_call? table
---@return CodeCompanion.ProposedEdit[]
local function get_edits(tool_call)
  if not tool_call then
    return {}
  end
  return vim.tbl_filter(function(edit)
    return #edit.from_lines > 0 or #edit.to_lines > 0
  end, tool_calls.get_acp_edits(tool_call))
end

---Show each fragment under its own file header in a read-only diff
---@param opts { edits: CodeCompanion.ProposedEdit[], banner: string, keys: table }
---@return { bufnr: number, winnr: number, close: function }
local function open_unified_diff(opts)
  local display = require("codecompanion.config").display
  local ui = require("codecompanion.utils.ui")
  local preview = require("codecompanion.interactions.chat.helpers.approval_prompt").unified_diff(opts.edits)
  local window = vim.tbl_deep_extend("force", {}, display.chat.floating_window, display.diff.window, {
    ft = "diff",
    title = fmt("Proposed edits (%d)", #opts.edits),
    lock = true,
    ignore_keymaps = true,
  })
  local bufnr, winnr = ui.create_float(vim.split(preview, "\n", { plain = true }), window)
  vim.bo[bufnr].bufhidden = "wipe"
  if display.diff.show_banner then
    ui.set_winbar(winnr, opts.banner, "CodeCompanionDiffBanner")
  end

  vim.keymap.set("n", opts.keys.next_hunk, function()
    vim.fn.search("^@@ ", "w")
  end, { buffer = bufnr, desc = "Next hunk" })
  vim.keymap.set("n", opts.keys.previous_hunk, function()
    vim.fn.search("^@@ ", "bw")
  end, { buffer = bufnr, desc = "Previous hunk" })

  return {
    bufnr = bufnr,
    winnr = winnr,
    close = function()
      vim.api.nvim_win_close(winnr, true)
    end,
  }
end

---Set up keymaps on the diff buffer for ACP permission responses
---@param opts { diff_ui: { bufnr: number, resolved?: boolean, close: function }, kind_map: table<string, string>, keys: table, request: table, on_done: fun(choice_label: string) }
local function setup_diff_keymaps(opts)
  for kind, option_id in pairs(opts.kind_map) do
    local lhs = key_for_kind({ kind = kind, keys = opts.keys })
    if lhs and option_id then
      local label = (ACP_OPTIONS[kind] and ACP_OPTIONS[kind].label) or kind
      vim.keymap.set("n", lhs, function()
        if opts.diff_ui.resolved then
          return
        end
        opts.diff_ui.resolved = true
        opts.on_done(label)
        opts.request.respond(option_id, false)
        opts.diff_ui:close()
      end, {
        buffer = opts.diff_ui.bufnr,
        desc = label,
        silent = true,
        nowait = true,
      })
    end
  end

  vim.keymap.set("n", "q", function()
    opts.diff_ui:close()
  end, {
    buffer = opts.diff_ui.bufnr,
    desc = "Close diff",
    silent = true,
    nowait = true,
  })
end

---Open the floating diff view for an ACP permission request
---@param permission table
local function open_diff_view(permission)
  local kind_map = build_kind_map(permission.request.options)
  local keys = labels.keymaps()
  local banner = build_banner({ kind_map = kind_map, keys = keys })
  local diff_ui
  if #permission.edits > 1 then
    diff_ui = open_unified_diff({ edits = permission.edits, banner = banner, keys = keys })
  else
    local edit = permission.edits[1]
    diff_ui = require("codecompanion.helpers").show_diff({
      from_lines = edit.from_lines,
      to_lines = edit.to_lines,
      banner = banner,
      chat_bufnr = permission.chat.bufnr,
      diff_id = math.random(1000000),
      ft = vim.filetype.match({ filename = edit.path }) or "text",
      keymaps = {
        on_reject = function()
          permission.on_done(labels.reject)
          local rejected = find_reject_option(permission.request.options)
          permission.request.respond(rejected, false)
        end,
      },
      skip_default_keymaps = true,
      title = vim.fn.fnamemodify(edit.path, ":."),
    })
  end

  setup_diff_keymaps({
    diff_ui = diff_ui,
    kind_map = kind_map,
    keys = keys,
    request = permission.request,
    on_done = permission.on_done,
  })
end

---Build the approval choices for an ACP permission request
---@param opts { permission: table, has_diff: boolean }
---@return CodeCompanion.Chat.ApprovalChoice[]
local function build_choices(opts)
  local permission = opts.permission
  local choices = {}

  if opts.has_diff then
    table.insert(
      choices,
      labels.build_choice("view", function()
        log:debug("[acp::request_permission] Opening diff for review")
        open_diff_view(permission)
      end)
    )
  end

  for _, opt in ipairs(permission.request.options or {}) do
    local option = ACP_OPTIONS[opt.kind]
    if option and option.keymap then
      table.insert(
        choices,
        labels.build_choice(option.keymap, function()
          permission.request.respond(opt.optionId, false)
        end)
      )
    end
  end

  table.insert(
    choices,
    labels.build_choice("cancel", function()
      permission.request.respond(nil, true)
    end)
  )

  return choices
end

---Allow the user to approve from within the chat buffer
---@param opts { permission: table, choices: CodeCompanion.Chat.ApprovalChoice[], title?: string, prompt: string, call_id?: string }
local function approve_in_chat(opts)
  local permission = opts.permission
  local approval_prompt = require("codecompanion.interactions.chat.helpers.approval_prompt")
  permission.on_done = approval_prompt.request(permission.chat, {
    call_id = opts.call_id,
    choices = opts.choices,
    id = permission.request.id,
    name = permission.request.tool_call and permission.request.tool_call.kind or nil,
    prompt = opts.prompt,
    title = opts.title,
  })
end

---Get the shell command from an agent's input
---@param command any
---@return string|nil
local function get_shell_command(command)
  if type(command) ~= "table" then
    return command
  end
  for _, part in ipairs(command) do
    if type(part) ~= "string" then
      return nil
    end
  end

  -- NOTE: Codex sends as an argv array such as `{ "bash", "-lc", "ls" }`
  if #command == 3 and SHELLS[command[1]] and (command[2] == "-c" or command[2] == "-lc") then
    return command[3]
  end

  return table.concat(command, " ")
end

---Does the chat's approval mode let the agent go ahead without asking?
---@param chat CodeCompanion.Chat
---@param opts { tool_call?: table }
---@return boolean
local function is_approved_by_mode(chat, opts)
  local tool_call = opts.tool_call
  local mode = approvals:get_mode(chat.bufnr)
  if mode == "yolo" then
    return true
  end
  if mode ~= "auto" or type(tool_call) ~= "table" then
    return false
  end

  -- Codex sends shell commands as reads and searches, so a command is judged on the command itself
  local raw_input = type(tool_call.rawInput) == "table" and tool_call.rawInput or {}
  if tool_call.kind == "execute" or raw_input.command ~= nil then
    return approvals.is_safe_command(get_shell_command(raw_input.command))
  end

  return AUTO_APPROVED_KINDS[tool_call.kind] == true
end

---Show the permission request to the user and handle their response
---@param chat CodeCompanion.Chat
---@param request table
---@return nil
function M.confirm(chat, request)
  local tool_call = request.tool_call

  -- Never allow_always, as the agent keeps that grant after the chat leaves the mode
  local allow_once = build_kind_map(request.options).allow_once
  if allow_once and is_approved_by_mode(chat, { tool_call = tool_call }) then
    log:debug("[acp::request_permission] Approved by the chat's approval mode")
    return request.respond(allow_once, false)
  end

  local edits = get_edits(tool_call)
  local permission = { chat = chat, request = request, edits = edits }
  local choices = build_choices({ permission = permission, has_diff = #edits > 0 })

  -- `K` on a subagent's prompt opens the subagent, as its tool call ID would clash with the parent's
  local subagent = request.session_id and chat.subagents[request.session_id]
  local requester = subagent and fmt("_%s:_ ", subagent_summary.get_label(subagent)) or ""
  local call_id = subagent and subagent.info.id or (tool_call and tool_call.toolCallId)

  if #edits == 0 then
    if not tool_call then
      return approve_in_chat({
        call_id = call_id,
        permission = permission,
        choices = choices,
        prompt = requester .. "Agent requested permission",
      })
    end
    return approve_in_chat({
      call_id = call_id,
      choices = choices,
      permission = permission,
      prompt = requester
        .. tool_calls.format_approval(formatter.tool_message({ tool_call = tool_call, adapter = chat.adapter })),
    })
  end

  local title = #edits == 1 and fmt("%sProposed edits for `%s`:", requester, vim.fn.fnamemodify(edits[1].path, ":."))
    or fmt("%sProposed edits (%d):", requester, #edits)

  local approval_prompt = require("codecompanion.interactions.chat.helpers.approval_prompt")
  approval_prompt.present_diff({
    chat_bufnr = chat.bufnr,
    edits = edits,
    title = title,
    approve = function(prompt_opts)
      approve_in_chat(vim.tbl_extend("force", prompt_opts, { permission = permission, choices = choices }))
    end,
    open_diff_view = function()
      open_diff_view(permission)
    end,
  })
end

return M
