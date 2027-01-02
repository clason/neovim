" Legacy interface of vim.os.clipboard.

" Vimscript functions in g:clipboard cannot be passed to Lua.
function! provider#clipboard#SaveConfig() abort
  let s:config = deepcopy(g:clipboard)
endfunction

function! provider#clipboard#CallConfig(method, reg, args) abort
  return call(s:config[a:method][a:reg], a:args)
endfunction

" Deprecated: use getreg() and setreg() instead.
function! provider#clipboard#Call(method, args) abort
  call v:lua.vim.deprecate('provider#clipboard#Call()', 'getreg() or setreg()', '0.16')
  return v:lua.require'vim.os.clipboard'._call(a:method, a:args)
endfunction

function! provider#clipboard#Executable() abort
  return v:lua.require'vim.os.clipboard'._detect()
endfunction

function! provider#clipboard#Error() abort
  return luaeval("select(2, require('vim.os.clipboard')._detect())")
endfunction

" Sets g:loaded_clipboard_provider, see |provider-reload|.
call has('clipboard')
