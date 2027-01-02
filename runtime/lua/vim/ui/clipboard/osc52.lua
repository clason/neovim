local M = {}

--- Return the OSC 52 escape sequence
---
--- @param clipboard string The clipboard to read from or write to
--- @param contents string The Base64 encoded contents to write to the clipboard, or '?' to read
---                        from the clipboard
local function osc52(clipboard, contents)
  return string.format('\027]52;%s;%s\027\\', clipboard, contents)
end

--- @param reg string
--- @return fun(text: string)
function M._copy(reg)
  local clipboard = reg == '+' and 'c' or 'p'
  return function(text)
    -- The data to be written here can be quite long.
    vim.api.nvim_ui_send(osc52(clipboard, vim.base64.encode(text)))
  end
end

--- @deprecated
--- @param reg string
--- @return fun(lines: string[])
function M.copy(reg)
  vim.deprecate("require('vim.ui.clipboard.osc52').copy()", "g:clipboard = 'osc52'", '0.16')
  return function(lines)
    M._copy(reg)(table.concat(lines, '\n'))
  end
end

--- @param reg string
--- @return fun(): string?
function M._paste(reg)
  local clipboard = reg == '+' and 'c' or 'p'
  return function()
    local contents = nil --- @type string?
    -- timeout=0: we manage the staged 1s/9s timeout via vim.wait below.
    local id = vim.tty.request(osc52(clipboard, '?'), { timeout = 0 }, function(resp)
      local encoded = resp:match('\027%]52;%w?;([A-Za-z0-9+/=]*)')
      if encoded then
        contents = vim.base64.decode(encoded)
        return true
      end
    end)

    -- Wait 1s first for terminals that respond quickly
    local ok, res = vim.wait(1000, function()
      return contents ~= nil
    end)

    if res == -1 then
      -- If no response was received after 1s, print a message and keep waiting
      vim.api.nvim_echo(
        { { 'Waiting for OSC 52 response from the terminal. Press Ctrl-C to interrupt...' } },
        false,
        {}
      )
      ok, res = vim.wait(9000, function()
        return contents ~= nil
      end)
    end

    if not ok then
      pcall(vim.api.nvim_del_autocmd, id)
      if res == -1 then
        vim.notify(
          'Timed out waiting for a clipboard response from the terminal',
          vim.log.levels.WARN
        )
      elseif res == -2 then
        -- Clear message area
        vim.api.nvim_echo({ { '' } }, false)
      end
    end
    return contents
  end
end

--- @deprecated
--- @param reg string
--- @return fun(): string[]|0
function M.paste(reg)
  vim.deprecate("require('vim.ui.clipboard.osc52').paste()", "g:clipboard = 'osc52'", '0.16')
  return function()
    local text = M._paste(reg)()
    return text and vim.split(text, '\n') or 0
  end
end

return M
