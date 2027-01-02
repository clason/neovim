--- @brief
---
--- Access to the system |clipboard|, for the registers "+" and "*". By default this uses a
--- |clipboard-tool|. Nvim calls these functions whenever it needs the clipboard, so you can replace
--- them to change what happens, and call the original function to keep the default behavior.
---
--- Example: convert line endings when pasting:
---
--- ```lua
--- local get = vim.os.clipboard.get
--- vim.os.clipboard.get = function(reg)
---   local text, opts = get(reg)
---   return text and text:gsub('\r\n', '\n'), opts
--- end
--- ```
---
--- If there is no |clipboard-tool|, replace both functions before Nvim uses the clipboard (see
--- |provider-reload|), so that it is enabled.

local M = {}

--- @alias vim.os.clipboard.Copy fun(text: string, regtype: string)
--- @alias vim.os.clipboard.Paste fun(): string?, string? Text (nil if it failed) and regtype (if known).

--- @class (private) vim.os.clipboard.Tool
--- @field name string
--- @field copy table<string, string[]|vim.os.clipboard.Copy> By register.
--- @field paste table<string, string[]|vim.os.clipboard.Paste> By register.
---
--- Do not wait for copy commands. They may keep running, and own the selection until they exit.
--- @field cache_enabled? boolean

--- Last copied text. "+" and "*" share this if they use the same copy command.
--- @class (private) vim.os.clipboard.Selection
--- @field text? string
--- @field regtype? string
--- @field job? integer Copy command.

local tool --- @type vim.os.clipboard.Tool|false|nil False if there is none, nil if not loaded.
local tool_err --- @type string? Why there is no tool.
local selections = {} --- @type table<string, vim.os.clipboard.Selection>
local last_error --- @type string?

--- Shows an error of a command, but does not repeat it.
---
--- @param cmd string[]
--- @param msg string|integer
local function cmd_error(cmd, msg)
  msg = ('clipboard: error invoking %s: %s'):format(cmd[1], msg)
  if msg ~= last_error then
    last_error = msg
    vim.api.nvim_echo({ { msg, 'WarningMsg' } }, true, {})
  end
end

--- Joins lines as used by Vimscript, where "\n" represents NUL. |NL-used-for-Nul|
---
--- @param lines any[]
--- @return string? # nil if a line is not a string.
local function to_text(lines)
  local ret = {} --- @type string[]
  for i, line in ipairs(lines) do
    if type(line) ~= 'string' then
      return nil
    end
    ret[i] = line:find('\n', 1, true) and line:gsub('\n', '\0') or line
  end
  return table.concat(ret, '\n')
end

--- Reverts to_text().
---
--- @param text string
--- @return string[]
local function to_lines(text)
  local ret = vim.split(text, '\n', { plain = true })
  if text:find('\0', 1, true) then
    for i, line in ipairs(ret) do
      ret[i] = line:gsub('%z', '\n')
    end
  end
  return ret
end

--- Adapts a function which gets lines.
---
--- @param fn fun(lines: string[], regtype: string)
--- @return vim.os.clipboard.Copy
local function copy_lines(fn)
  return function(text, regtype)
    fn(to_lines(text), regtype)
  end
end

--- Adapts a function which returns lines, `{ lines, regtype }`, or 0 if it failed.
---
--- @param fn fun(): any
--- @return vim.os.clipboard.Paste
local function paste_lines(fn)
  return function()
    local lines, regtype = fn(), nil
    if lines == 0 then
      return nil
    elseif type(lines) == 'table' and #lines == 2 and type(lines[1]) == 'table' then
      lines, regtype = lines[1], lines[2]
    end
    local text = vim.islist(lines) and to_text(lines)
    return text or error('clipboard: provider returned invalid data', 0), regtype
  end
end

--- @param name string
--- @param copy string[]
--- @param paste string[]
--- @param copy_star? string[] Defaults to `copy`.
--- @param paste_star? string[] Defaults to `paste`.
--- @return vim.os.clipboard.Tool
local function cmd_tool(name, copy, paste, copy_star, paste_star)
  return {
    name = name,
    copy = { ['+'] = copy, ['*'] = copy_star or copy },
    paste = { ['+'] = paste, ['*'] = paste_star or paste },
    cache_enabled = true,
  }
end

--- Builtin tools, by their name in |g:clipboard|.
--- @type table<string, fun(): vim.os.clipboard.Tool>
local tools = {
  clip = function()
    return cmd_tool(
      'clip',
      { 'clip' },
      { 'powershell', '-NoProfile', '-NoLogo', '-Command', 'Get-Clipboard' }
    )
  end,
  doitclient = function()
    return cmd_tool('doitclient', { 'doitclient', 'wclip' }, { 'doitclient', 'wclip', '-r' })
  end,
  lemonade = function()
    return cmd_tool('lemonade', { 'lemonade', 'copy' }, { 'lemonade', 'paste' })
  end,
  osc52 = function()
    local osc52 = require('vim.ui.clipboard.osc52')
    return {
      name = 'OSC 52',
      copy = { ['+'] = osc52._copy('+'), ['*'] = osc52._copy('*') },
      paste = { ['+'] = osc52._paste('+'), ['*'] = osc52._paste('*') },
    }
  end,
  pbcopy = function()
    local ret = cmd_tool(
      'pbcopy',
      { 'env', '-u', 'LC_ALL', 'LC_CTYPE=UTF-8', 'pbcopy' },
      { 'env', '-u', 'LC_ALL', 'LC_CTYPE=UTF-8', 'pbpaste' }
    )
    ret.cache_enabled = false
    return ret
  end,
  putclip = function()
    return cmd_tool('putclip', { 'putclip' }, { 'getclip' })
  end,
  termux = function()
    return cmd_tool('termux-clipboard', { 'termux-clipboard-set' }, { 'termux-clipboard-get' })
  end,
  tmux = function()
    local version = vim.version.parse(vim.system({ 'tmux', '-V' }):wait().stdout or '')
    return cmd_tool(
      'tmux',
      version and vim.version.ge(version, { 3, 2, 0 }) and { 'tmux', 'load-buffer', '-w', '-' }
        or { 'tmux', 'load-buffer', '-' },
      { 'sh', '-c', 'tmux refresh-client -l && sleep 0.05 && tmux save-buffer -' }
    )
  end,
  wayclip = function()
    return cmd_tool('wayclip', { 'waycopy' }, { 'waypaste' }, { 'waycopy', '-p' }, {
      'waypaste',
      '-p',
    })
  end,
  win32yank = function()
    local exe = 'win32yank.exe'
    if vim.fn.has('wsl') == 1 then
      local path = vim.fn.exepath(exe)
      exe = vim.fn.getftype(path) == 'link' and vim.fn.resolve(path) or exe
    end
    return cmd_tool('win32yank', { exe, '-i', '--crlf' }, { exe, '-o', '--lf' })
  end,
  ['wl-copy'] = function()
    return cmd_tool(
      'wl-copy',
      { 'wl-copy', '--type', 'text/plain' },
      { 'wl-paste', '--no-newline' },
      { 'wl-copy', '--primary', '--type', 'text/plain' },
      { 'wl-paste', '--no-newline', '--primary' }
    )
  end,
  xclip = function()
    return cmd_tool(
      'xclip',
      { 'xclip', '-quiet', '-i', '-selection', 'clipboard' },
      { 'xclip', '-o', '-selection', 'clipboard' },
      { 'xclip', '-quiet', '-i', '-selection', 'primary' },
      { 'xclip', '-o', '-selection', 'primary' }
    )
  end,
  xsel = function()
    return cmd_tool(
      'xsel',
      { 'xsel', '--nodetach', '-i', '-b' },
      { 'xsel', '-o', '-b' },
      { 'xsel', '--nodetach', '-i', '-p' },
      { 'xsel', '-o', '-p' }
    )
  end,
}

--- Tools to look for if g:clipboard is not set, in this order.
--- @type { name: string, exe: string[], env?: string, check?: fun(): boolean }[]
local candidates = {
  { name = 'wl-copy', exe = { 'wl-copy', 'wl-paste' }, env = 'WAYLAND_DISPLAY' },
  { name = 'wayclip', exe = { 'waycopy', 'waypaste' }, env = 'WAYLAND_DISPLAY' },
  {
    name = 'xsel',
    exe = { 'xsel' },
    env = 'DISPLAY',
    check = function()
      local cmd = { 'xsel', '-o', '-b' }
      return vim.system(cmd, { stdout = false, stderr = false }):wait().code == 0
    end,
  },
  { name = 'xclip', exe = { 'xclip' }, env = 'DISPLAY' },
  { name = 'lemonade', exe = { 'lemonade' } },
  { name = 'doitclient', exe = { 'doitclient' } },
  { name = 'win32yank', exe = { 'win32yank.exe' } },
  { name = 'putclip', exe = { 'putclip', 'getclip' } },
  { name = 'clip', exe = { 'clip', 'powershell' } },
  { name = 'termux', exe = { 'termux-clipboard-set' } },
  { name = 'tmux', exe = { 'tmux' }, env = 'TMUX' },
}

--- @return string? # Key in `tools`.
local function find_builtin()
  if vim.fn.has('mac') == 1 then
    return 'pbcopy'
  end

  for _, c in ipairs(candidates) do
    if
      (not c.env or (vim.env[c.env] or '') ~= '')
      and vim.iter(c.exe):all(function(exe)
        return vim.fn.executable(exe) == 1
      end)
      and (not c.check or c.check())
    then
      return c.name
    end
  end

  local termfeatures = vim.g.termfeatures or {} --- @type { osc52?: boolean }
  -- Don't use OSC 52 when 'clipboard' is set. It can be slow and cause a lot
  -- of user prompts. Users can opt-in to it by setting g:clipboard manually.
  if termfeatures.osc52 and vim.o.clipboard == '' then
    return 'osc52'
  end
end

--- @param config any Value of g:clipboard.
--- @return vim.os.clipboard.Tool?
local function from_config(config)
  if type(config) == 'string' then
    return tools[config] and tools[config]()
  end

  --- @param v any
  local function is_dict(v)
    return type(v) == 'table' and not vim.islist(v)
  end
  if not (is_dict(config) and is_dict(config.copy) and is_dict(config.paste)) then
    return nil
  end
  vim.fn['provider#clipboard#SaveConfig']()

  --- @param method 'copy'|'paste'
  --- @param reg string
  local function get(method, reg)
    local v = config[method][reg]
    if type(v) == 'string' then
      return vim.split(v, ' ', { plain = true, trimempty = true })
    elseif v == vim.NIL then -- Vimscript function.
      v = function(...)
        return vim.fn['provider#clipboard#CallConfig'](method, reg, { ... })
      end
    end
    return type(v) ~= 'function' and v or (method == 'copy' and copy_lines or paste_lines)(v)
  end

  return {
    name = config.name or 'g:clipboard',
    copy = { ['+'] = get('copy', '+'), ['*'] = get('copy', '*') },
    paste = { ['+'] = get('paste', '+'), ['*'] = get('paste', '*') },
    cache_enabled = not vim.list_contains({ 0, false, vim.NIL }, config.cache_enabled or 0),
  }
end

--- @return vim.os.clipboard.Tool # Uses a custom autoload/provider/clipboard.vim.
local function script_tool()
  local ret = { name = 'autoload/provider/clipboard.vim', copy = {}, paste = {} }
  for _, reg in ipairs({ '+', '*' }) do
    ret.copy[reg] = copy_lines(function(lines, regtype)
      vim.fn['provider#clipboard#Call']('set', { lines, regtype, reg })
    end)
    ret.paste[reg] = paste_lines(function()
      return vim.fn['provider#clipboard#Call']('get', { reg })
    end)
  end
  return ret
end

--- @param new vim.os.clipboard.Tool|false
local function set_tool(new)
  tool = new
  selections = { ['+'] = {}, ['*'] = {} }
  if new and vim.deep_equal(new.copy['+'], new.copy['*']) then
    selections['*'] = selections['+']
  end
end

--- @return vim.os.clipboard.Tool|false|nil
local function load_tool()
  if tool == nil then
    local enabled = vim.fn.has('clipboard') == 1 -- Calls _load().
    if tool == nil and enabled then
      set_tool(script_tool()) -- Another script was loaded.
    end
  end
  return tool
end

--- Copies with a command.
---
--- @param selection vim.os.clipboard.Selection
--- @param cmd string[]
--- @param owner? boolean Do not wait for the command: it may own the selection until it exits.
local function copy_cmd(selection, cmd, owner)
  local prev = selection.job
  local output = {} --- @type string[]
  local function on_output(_, lines)
    vim.list_extend(output, lines)
  end
  local ok, job = pcall(vim.fn.jobstart, cmd, {
    cwd = owner and '/' or nil,
    detach = owner,
    on_stdout = not owner and on_output or nil,
    on_stderr = on_output,
    stdout_buffered = true,
    stderr_buffered = true,
    on_exit = function(id, code)
      if selection.job == id then
        selection.job = nil
      end
      if code > 0 and code < 128 then -- Code is 128+SIGNUM if the process was stopped by a signal.
        cmd_error(cmd, vim.iter(output):find(function(line)
          return line ~= ''
        end) or code)
      end
    end,
  })
  if not ok or job <= 0 then
    cmd_error(cmd, ok and 'not executable' or job)
    return
  end
  selection.job = job
  vim.fn.chansend(job, selection.text --[[@as string]])
  vim.fn.chanclose(job, 'stdin')

  if not owner then
    vim.fn.jobwait({ job })
  else
    if cmd[1] == 'xclip' then -- xclip does not close stdout when receiving input via stdin.
      vim.fn.chanclose(job, 'stdout')
    end
    if prev then
      -- The previous owner should exit when the new one takes ownership, but stop it to be sure that
      -- we don't fill up the job table.
      vim.defer_fn(function()
        vim.fn.jobstop(prev)
      end, 1000)
    end
  end
end

--- @param cmd string[]
--- @return string? # Output, or nil if it failed.
local function paste_cmd(cmd)
  local ok, ret = pcall(function()
    local obj = vim.system(cmd, { stdin = '', timeout = 10000 })
    -- Wait only for the exit, because a forked process may keep the output open.
    obj:wait(nil, function()
      return obj:is_closing()
    end)
    obj:close()
    return obj:wait()
  end)
  if not ok then
    cmd_error(cmd, ret --[[@as string]])
  elseif ret.code == 0 then
    return ret.stdout
  elseif ret.code == 124 then
    cmd_error(cmd, 'timed out')
  else
    cmd_error(cmd, (ret.stderr .. ret.stdout):match('[^\r\n]+') or ret.code)
  end
end

--- @class vim.os.clipboard.Opts
--- @inlinedoc
---
--- "v", "V" or "b" as for |setreg()|. By default, "V" if the text ends with a newline, else "v".
--- @field regtype? string

--- Gets (pastes) the text from the clipboard.
---
--- @param reg '+'|'*'
--- @return string? text Text, or nil if it failed. May contain any bytes, including NUL.
--- @return vim.os.clipboard.Opts? opts As for |vim.os.clipboard.set()|.
function M.get(reg)
  local t = load_tool()
  if not t then
    return nil
  end

  local selection = selections[reg]
  vim.fn.jobwait({ selection.job }, 0) -- Its exit may not be handled yet.
  if selection.job then
    return selection.text, { regtype = selection.regtype }
  end

  local paste = t.paste[reg]
  local text, regtype --- @type string?, string?
  if type(paste) == 'function' then
    text, regtype = paste()
  else
    text = paste_cmd(paste)
  end
  if not regtype and text == selection.text then
    regtype = selection.regtype -- Not changed since the last copy, for which it is known.
  end
  return text, { regtype = regtype }
end

--- Copies text to the clipboard.
---
--- @param reg '+'|'*'
--- @param text string May contain any bytes, including NUL.
--- @param opts? vim.os.clipboard.Opts
function M.set(reg, text, opts)
  vim.validate('text', text, 'string')
  vim.validate('opts', opts, 'table', true)
  local t = load_tool()
  if not t then
    return
  end

  local selection = selections[reg]
  selection.text = text
  selection.regtype = opts and opts.regtype or vim.endswith(text, '\n') and 'V' or 'v'
  local copy = t.copy[reg]
  if type(copy) == 'function' then
    copy(text, selection.regtype)
  else
    copy_cmd(selection, copy, t.cache_enabled)
  end
end

local builtin = { get = M.get, set = M.set }

--- Gets the name of the |clipboard-tool| which Nvim uses.
---
--- To use another tool after |g:clipboard| was changed, see |provider-reload|.
---
--- @return string? name Name as shown by |:checkhealth|, e.g. "pbcopy" or "OSC 52". If the clipboard
---                      functions were replaced and there is no tool: "vim.os.clipboard".
--- @return string? err Reason, if the clipboard is not available.
function M.get_tool()
  local t = load_tool()
  if vim.fn.has('clipboard') == 0 then
    return nil, tool_err or 'clipboard: disabled by g:loaded_clipboard_provider'
  end
  return t and t.name or 'vim.os.clipboard'
end

--- Chooses the clipboard tool.
---
--- @return string name Name of the tool, or empty if there is none.
--- @return string err
function M._detect()
  local config = vim.g.clipboard
  local err = 'clipboard: no clipboard tool found'
  -- g:clipboard=false explicitly opts in to the builtin tools.
  if config == nil or config == false then
    config = find_builtin()
  else
    err = 'clipboard: invalid g:clipboard'
  end
  set_tool(from_config(config) or false)
  tool_err = nil
  if tool then
    return tool.name, ''
  elseif M.get ~= builtin.get and M.set ~= builtin.set then
    return 'vim.os.clipboard', ''
  end
  tool_err = err
  return '', err
end

--- Called by the core if g:loaded_clipboard_provider is not set.
function M._load()
  if vim.g.loaded_clipboard_provider ~= nil then
    return -- Set by a custom script.
  end
  vim.g.loaded_clipboard_provider = 0 -- In case of an error.
  if M._detect() ~= '' then
    vim.g.loaded_clipboard_provider = 2
  end
end

--- Called by the core.
---
--- @param reg '+'|'*'
--- @return [string, string]? # Text and regtype. The core checks if they are valid.
function M._get(reg)
  local text, opts = M.get(reg)
  if text == nil then
    return nil -- The error was already shown.
  end
  local regtype = opts and opts.regtype or ''
  if regtype == '' and type(text) == 'string' then
    regtype = (text == '' or vim.endswith(text, '\n')) and 'V' or 'v'
  end
  return { text, regtype }
end

--- Called by the core.
---
--- @param reg '+'|'*'|'"'
--- @param text string
--- @param regtype string
function M._set(reg, text, regtype)
  if reg ~= '"' then
    M.set(reg, text, { regtype = regtype })
    return
  end
  M.set('+', text, { regtype = regtype })
  -- Once is enough if the tool uses the same command for both.
  if M.set ~= builtin.set or selections['+'] ~= selections['*'] then
    M.set('*', text, { regtype = regtype })
  end
end

--- Called by provider#clipboard#Call(), which is deprecated.
---
--- @param method 'get'|'set'
--- @param args any[]
--- @return any
function M._call(method, args)
  if method == 'set' then
    M._set(args[3], assert(to_text(args[1])), args[2])
    return 0
  end
  local ret = M._get(args[1])
  return ret and { to_lines(ret[1]), ret[2] } or 0
end

return M
