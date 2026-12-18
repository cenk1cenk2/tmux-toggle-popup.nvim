local M = {
  _ = {
    ---@type table<string, number>
    autocmd_to_kill = {},
    ---@type table<string, tmux-toggle-popup.SessionIdentifier>
    sessions = {},
    ---@type string?
    toggle_command = nil,
    ---@type tmux-toggle-popup.Backend?
    backend = nil,
  },
}

local config = require("tmux-toggle-popup.config")
local log = require("tmux-toggle-popup.log")
local utils = require("tmux-toggle-popup.utils")
local Job = require("plenary.job")

local AUGROUP_TO_KILL = "tmux-toggle-popup.to-kill"

---@alias tmux-toggle-popup.Backend "legacy-popup" | "floating-pane"

---@class tmux-toggle-popup.Session: tmux-toggle-popup.ConfigUiSize, tmux-toggle-popup.SessionIdentifier
---@field socket_name string? --- Socket name for the TMUX session, you can give this if you want to isolate your popup to a specific session.
---@field command string[]? --- The starting command for the popup, will use the default tmux command if not given.
---@field inherit_env boolean? --- Inherit the global environment values for your session.
---@field inherit_vim_env boolean? --- Inherit the vim.env values for your session.
---@field env fun(): table<string, ((fun (): string) | string)>? | table<string, ((fun (): string) | string)>? --- Environment variables that are going to be passed to the popup.
---@field on_init ((fun (session: tmux-toggle-popup.Session, name?: string): string) | string)[]? --- Tmux commands that are going to be run inside the popup after being created.
---@field before_open ((fun (session: tmux-toggle-popup.Session, name?: string): string) | string)[]? --- Tmux commands that are going to be run on the main session the popup is opened.
---@field after_close ((fun (session: tmux-toggle-popup.Session, name?: string): string) | string)[]? --- Tmux commands that are going to be run on the main session the popup is closed.
---@field toggle tmux-toggle-popup.ToggleKeymap? --- Keymap for toggle operations.
---@field kill boolean?  --- Kill the session, on `VimLeavePre` event.
---@field flags tmux-toggle-popup.Flags? --- Additional flags for the session.

---@class tmux-toggle-popup.Flags
---@field no_border boolean? --- -B does not surround the popup by a border. floating-pane: -B none.
---@field close boolean? --- The -C flag closes any popup on the client. floating-pane: ignored.
---@field close_on_exit (true | 'on-success' | false)? --- -E closes the popup automatically when shell-command exits. Two -E closes the popup only if shell-command exited with success. floating-pane: the pane closes on exit, false keeps it open with -k.
---@field border string? --- -b sets the type of characters used for drawing popup borders.  When -B is specified, the -b option is ignored.  See popup-border-lines for possible values for border-lines. floating-pane: -B.
---@field target_client string? --- target-client. floating-pane: ignored.
---@field start_directory ((fun (): string | nil) | string)? --- -d directory. floating-pane: -c.
---@field popup_style string? --- -s sets the style for the popup (see “STYLES”).
---@field border_style string? --- -S sets the style for the popup border (see “STYLES”).
---@field target_pane string? --- target-pane. floating-pane: -t.
---@field title ((fun (session: tmux-toggle-popup.Session): string) | string)? --- -T is a format for the popup title (see “FORMATS”).

---@class tmux-toggle-popup.ToggleKeymap
---@field key string?
---@field mode ("switch" | "force-close" | "force-open")?

---@class tmux-toggle-popup.SessionIdentifier
---@field name string?
---@field id_format string?

---@param opts tmux-toggle-popup.SessionIdentifier
function M.validate_session_identifier(opts)
  vim.validate("name", opts.name, "string", true)
  vim.validate("id_format", opts.id_format, "string", true)
end

---@param opts tmux-toggle-popup.Session
function M.validate_session_options(opts)
  vim.validate("flags", opts.flags, "table", true)
  vim.validate("id_format", opts.id_format, "string", true)
  vim.validate("command", opts.command, "table", true)
  vim.validate("env", opts.env, { "function", "table" }, true)
  vim.validate("on_init", opts.on_init, "table", true)
  vim.validate("before_open", opts.before_open, "table", true)
  vim.validate("after_close", opts.after_close, "table", true)
  vim.validate("toggle", opts.toggle, "table", true)
  vim.validate("kill", opts.kill, "boolean", true)
  vim.validate("height", opts.height, { "number", "function" }, true)
  vim.validate("width", opts.height, { "number", "function" }, true)
end

---@param opts tmux-toggle-popup.Flags
function M.validate_session_flags(opts)
  vim.validate("no_border", opts.no_border, "boolean", true)
  vim.validate("close", opts.close, "boolean", true)
  vim.validate("close_on_exit", opts.close_on_exit, { "string", "boolean" }, true)
  vim.validate("border", opts.border, "string", true)
  vim.validate("target_client", opts.target_client, "string", true)
  vim.validate("start_directory", opts.start_directory, { "function", "string" }, true)
  vim.validate("popup_style", opts.popup_style, "string", true)
  vim.validate("border_style", opts.border_style, "string", true)
  vim.validate("target_pane", opts.target_pane, "string", true)
  vim.validate("title", opts.title, { "function", "string" }, true)
end

---@param opts? tmux-toggle-popup.Session
---@return tmux-toggle-popup.Session
function M.open(opts)
  local c = config.read()
  ---@type tmux-toggle-popup.Session
  opts = vim.tbl_deep_extend("force", {}, c, opts or {})

  M.validate_session_identifier(opts)
  M.validate_session_options(opts)
  M.validate_session_flags(opts.flags)

  local ui = require("tmux-toggle-popup.utils").calculate_ui(opts)

  if not require("tmux-toggle-popup.utils").is_tmux() then
    log.error("Not running inside tmux, aborting.")

    return
  end

  local session = M.format(opts)

  M.cache_tmux_popup_backend()

  local args = {
    "--name",
    opts.name,
    "--socket-name",
    opts.socket_name,
    "--id-format",
    session,
  }

  if M._.backend == "floating-pane" then
    vim.list_extend(args, {
      ("-x%s%%"):format(ui.width),
      ("-y%s%%"):format(ui.height),
      ("-X%s%%"):format(math.floor((100 - ui.width) / 2)),
      ("-Y%s%%"):format(math.floor((100 - ui.height) / 2)),
    })
  else
    vim.list_extend(args, {
      ("-w%s%%"):format(ui.width),
      ("-h%s%%"):format(ui.height),
    })
  end

  if opts.toggle and opts.toggle.key then
    vim.list_extend(args, { "--toggle-key", opts.toggle.key })

    if opts.toggle.mode then
      vim.list_extend(args, { "--toggle-mode", opts.toggle.mode })
    end
  end

  local env = {}

  if opts.inherit_vim_env then
    env = vim.tbl_extend("force", env, vim.fn.environ())
  end

  if opts.inherit_env then
    env = vim.tbl_extend("force", env, utils.self_or_result(c.env))
  end

  env = vim.tbl_extend("force", env, utils.self_or_result(opts.env))

  for key, value in pairs(env) do
    ---@type string?
    local v = utils.self_or_result(value)

    if vim.list_contains({ "nil", "function" }, type(v)) then
      v = ""
    end

    vim.list_extend(args, { "-e", key .. [[=]] .. v })
  end

  vim.list_extend(args, { "-e", "NVIM=" .. vim.v.servername })

  if opts.on_init and #opts.on_init > 0 then
    table.insert(args, "--on-init")
    table.insert(args, utils.tmux_serialize(opts.on_init, opts, session))
  end

  if opts.before_open and #opts.before_open > 0 then
    table.insert(args, "--before-open")
    table.insert(args, utils.tmux_serialize(opts.before_open, opts, session))
  end

  if opts.after_close and #opts.after_close > 0 then
    table.insert(args, "--after-close")
    table.insert(args, utils.tmux_serialize(opts.after_close, opts, session))
  end

  if M._.backend == "floating-pane" then
    vim.list_extend(args, M.parse_floating_pane_flags(opts))
  else
    vim.list_extend(args, M.parse_flags(opts))
  end

  if opts.command then
    vim.list_extend(args, opts.command)
  end

  M.cache_tmux_toggle_command()

  log.debug("Trying to spawn a new tmux command with: %s with arguments %s", M._.toggle_command, args)
  Job:new({
    command = M._.toggle_command,
    args = args,
    detached = true,
    on_exit = function(j, code)
      if code > 0 then
        log.error("Can not spawn tmux command: %d -> %s", code, j:stderr_result())

        return
      end

      log.debug("Finished tmux command: %s", j:result())
    end,
  }):start()

  M._.sessions[session] = opts

  if opts.kill then
    M._.autocmd_to_kill[session] = vim.api.nvim_create_autocmd({ "VimLeavePre" }, {
      group = vim.api.nvim_create_augroup(AUGROUP_TO_KILL, { clear = false }),
      pattern = "*",
      callback = function()
        ---@diagnostic disable-next-line: missing-fields
        M.kill_session(session, { detached = true }):start()
      end,
    })
  end

  return opts
end

function M.cache_tmux_toggle_command()
  if not M._.toggle_command then
    local stdout, _ = Job:new({
      command = "tmux",
      args = { "display", "-p", "#{@popup-toggle}" },
    }):sync(1000)

    if not stdout or #stdout == 0 or #stdout > 1 then
      error("Can not cache toggle script address.")
    end

    M._.toggle_command = stdout[1]

    log.debug("Tmux toggle script: %s", M._.toggle_command)
  end
end

function M.cache_tmux_popup_backend()
  if not M._.backend then
    local stdout, _ = Job:new({
      command = "tmux",
      args = { "display", "-p", "#{@popup-backend}" },
    }):sync(1000)

    if not stdout or #stdout > 1 then
      error("Can not cache popup backend.")
    end

    M._.backend = (stdout[1] == nil or stdout[1] == "") and "legacy-popup" or stdout[1]

    log.debug("Tmux popup backend: %s", M._.backend)
  end
end

--- Closes the popup covering the client or the window of the current neovim instance.
---@return boolean
function M.close()
  if not utils.is_tmux() or not vim.env["TMUX_PANE"] then
    log.debug("Not running inside tmux, nothing to close.")

    return false
  end

  M.cache_tmux_popup_backend()

  if M._.backend == "floating-pane" then
    local stdout, _ = Job:new({
      command = "tmux",
      args = { "list-panes", "-t", vim.env["TMUX_PANE"], "-F", "#{pane_modal_flag} #{pane_id}" },
    }):sync(1000)

    for _, line in ipairs(stdout or {}) do
      local modal, pane = line:match("^(%d) (%%%d+)$")

      if modal == "1" then
        local job = Job:new({
          command = "tmux",
          args = { "kill-pane", "-t", pane },
        })
        job:sync(1000)

        log.debug("Closed floating pane: %s", pane)

        return job.code == 0
      end
    end

    log.debug("No floating pane to close in the window of: %s", vim.env["TMUX_PANE"])

    return false
  end

  local stdout, _ = Job:new({
    command = "tmux",
    args = { "display-message", "-p", "-t", vim.env["TMUX_PANE"], "#{client_tty}" },
  }):sync(1000)

  if not stdout or #stdout == 0 or stdout[1] == "" then
    log.debug("Can not find the client for: %s", vim.env["TMUX_PANE"])

    return false
  end

  local job = Job:new({
    command = "tmux",
    args = { "display-popup", "-c", stdout[1], "-C" },
  })
  job:sync(1000)

  return job.code == 0
end

--- Aborts the kill process on the matching popup.
---@param opts? tmux-toggle-popup.SessionIdentifier
---@returns tmux-toggle-popup.Session
function M.save(opts)
  local c = config.read()
  ---@type tmux-toggle-popup.Session
  opts = vim.tbl_deep_extend("force", {}, c, opts or {})

  M.validate_session_identifier(opts)

  local session = M.format(opts)

  if not session then
    log.warn("Can not get session name for popup: %s", opts.id_format)

    return
  end

  local id = M._.autocmd_to_kill[session]

  if not id then
    return
  end

  vim.api.nvim_del_autocmd(id)

  M._.autocmd_to_kill[session] = nil

  log.info("Saved tmux session: %s", session)

  return opts
end

--- Aborts all the kill autocommands.
function M.save_all()
  pcall(vim.api.nvim_del_augroup_by_name, AUGROUP_TO_KILL)

  if vim.tbl_isempty(M._.autocmd_to_kill) then
    return
  end

  log.info("Saved tmux sessions: %s", table.concat(vim.tbl_keys(M._.autocmd_to_kill), ", "))

  M._.autocmd_to_kill = {}
end

---@param opts? tmux-toggle-popup.SessionIdentifier
---@returns tmux-toggle-popup.Session
function M.kill(opts)
  local c = config.read()
  ---@type tmux-toggle-popup.Session
  opts = vim.tbl_deep_extend("force", {}, c, opts or {})

  M.validate_session_identifier(opts)

  local session = M.format(opts)

  if not session then
    log.warn("Can not get session name for popup: %s", opts.id_format)

    return
  end

  ---@diagnostic disable-next-line: missing-fields
  M.kill_session(session, { detached = true }):start()

  M._.sessions[session] = nil

  log.info("Killed tmux session: %s -> %s", opts.name, session)

  return opts
end

--- Kills all managed sessions.
function M.kill_all()
  if vim.tbl_isempty(M._.sessions) then
    return
  end

  for _, session in ipairs(vim.tbl_keys(M._.sessions)) do
    ---@diagnostic disable-next-line: missing-fields
    M.kill_session(session, { detached = true }):start()
  end

  log.info("Killed tmux sessions: %s", table.concat(vim.tbl_keys(M._.sessions), ", "))

  M._.sessions = {}
end

---@param opts tmux-toggle-popup.SessionIdentifier
---@return string
function M.format(opts)
  local c = config.read()
  ---@type tmux-toggle-popup.Session
  opts = vim.tbl_deep_extend("force", {}, c, opts or {})

  log.debug("Trying to interpolate popup name: %s", opts.id_format)

  local stdout, code = Job:new({
    command = "tmux",
    args = {
      "display",
      "-p",
      opts.id_format,
    },
  }):sync(1000)

  if not stdout or #stdout == 0 then
    error(("Can not interpolate popup name: %s"):format(opts.id_format))
  end

  local session = table.concat(stdout, " "):gsub("[\n]", ""):gsub("{popup_name}", opts.name)
  if code > 0 or session == "" then
    error(("Can not get session name for popup: %s: %s"):format(opts.name, opts.id_format))
  end

  -- dont know why display -p fixes this formatting errors, maybe figure that out later
  session = session:gsub("[. ]", "_")

  log.debug("Got session name for popup: %s: %s -> %s", opts.name, opts.id_format, session)

  return session
end

---@param opts tmux-toggle-popup.Session
---@return string[]
function M.parse_flags(opts)
  local flags = {}

  if opts.flags.no_border then
    table.insert(flags, "-B")
  end

  if opts.flags.close then
    table.insert(flags, "-C")
  end

  if opts.flags.close_on_exit == "on-failure" then
    table.insert(flags, "-EE")
  elseif opts.flags.close_on_exit == true then
    table.insert(flags, "-E")
  end

  if opts.flags.border then
    vim.list_extend(flags, { "-b", opts.flags.border })
  end

  if opts.flags.target_client then
    vim.list_extend(flags, { "-c", opts.flags.target_client })
  end

  if opts.flags.start_directory then
    if type(opts.flags.start_directory) == "function" then
      opts.flags.start_directory = opts.flags.start_directory()
    end

    if opts.flags.start_directory ~= nil then
      vim.list_extend(flags, { "-d", opts.flags.start_directory })
    end
  end

  if opts.flags.popup_style then
    vim.list_extend(flags, { "-s", opts.flags.popup_style })
  end

  if opts.flags.border_style then
    vim.list_extend(flags, { "-S", opts.flags.border_style })
  end

  if opts.flags.target_pane then
    vim.list_extend(flags, { "-p", opts.flags.target_pane })
  end

  if opts.flags.title then
    if type(opts.flags.title) == "function" then
      opts.flags.title = opts.flags.title(opts)
    end

    if opts.flags.title ~= nil then
      vim.list_extend(flags, { "-T", opts.flags.title })
    end
  end

  return flags
end

---@param opts tmux-toggle-popup.Session
---@return string[]
function M.parse_floating_pane_flags(opts)
  local flags = {}

  if opts.flags.no_border then
    vim.list_extend(flags, { "-B", "none" })
  elseif opts.flags.border then
    vim.list_extend(flags, { "-B", opts.flags.border })
  end

  if opts.flags.close_on_exit == false then
    table.insert(flags, "-k")
  elseif opts.flags.close_on_exit == "on-failure" then
    log.debug("Floating panes can not stay open only on failure, closing on exit instead.")
  end

  if opts.flags.start_directory then
    if type(opts.flags.start_directory) == "function" then
      opts.flags.start_directory = opts.flags.start_directory()
    end

    if opts.flags.start_directory ~= nil then
      vim.list_extend(flags, { "-c", opts.flags.start_directory })
    end
  end

  if opts.flags.popup_style then
    vim.list_extend(flags, { "-s", opts.flags.popup_style })
  end

  if opts.flags.border_style then
    vim.list_extend(flags, { "-S", opts.flags.border_style })
  end

  if opts.flags.target_pane then
    vim.list_extend(flags, { "-t", opts.flags.target_pane })
  end

  if opts.flags.title then
    if type(opts.flags.title) == "function" then
      opts.flags.title = opts.flags.title(opts)
    end

    if opts.flags.title ~= nil then
      vim.list_extend(flags, { "-T", opts.flags.title })
    end
  end

  return flags
end

---
---@param session string
---@param opts? Job
---@return Job
function M.kill_session(session, opts)
  return Job:new(vim.tbl_extend("force", opts or {}, {
    command = "tmux",
    args = {
      "kill-session",
      "-t",
      session,
    },
  }))
end

---Checks if a tmux session exists.
---@param opts? tmux-toggle-popup.SessionIdentifier
---@return boolean
function M.has_session(opts)
  local c = config.read()
  ---@type tmux-toggle-popup.Session
  opts = vim.tbl_deep_extend("force", {}, c, opts or {})

  M.validate_session_identifier(opts)

  local session = M.format(opts)

  if not session then
    log.warn("Can not get session name for popup: %s", opts.id_format)

    return false
  end

  local job = Job:new({
    command = "tmux",
    args = {
      "has-session",
      "-t",
      session,
    },
  })

  job:sync(1000)

  return job.code == 0
end

return M
