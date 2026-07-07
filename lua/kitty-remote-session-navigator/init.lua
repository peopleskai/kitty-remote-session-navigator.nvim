--- kitty-remote-session-navigator.nvim
---
--- Seamless <C-hjkl> navigation between Neovim splits and kitty OS windows,
--- built to survive persistent remote sessions (ZMX, tmux, ...) where the
--- KITTY_LISTEN_ON environment variable goes stale after re-attaching.
---
--- Instead of trusting the (possibly stale) KITTY_LISTEN_ON env var, we read
--- the current kitty remote-control address from a cache file that the SSH
--- RemoteCommand refreshes on every connection. See the README for the SSH and
--- kitty configuration this plugin expects.

local M = {}

---@class KittyNavigatorConfig
---@field listen_on_file? string Path to the cache file holding the fresh KITTY_LISTEN_ON value.
---@field keymaps? boolean Whether to register the default <C-hjkl> keymaps (default: true).
---@field set_is_vim? boolean Whether to set the IS_VIM kitty user var on focus (default: true).
---@field kitten? string Name/path of the kitten executable (default: 'kitten').

---@type KittyNavigatorConfig
local defaults = {
  listen_on_file = nil, -- resolved lazily to $XDG_CACHE_HOME/kitty/listen_on
  keymaps = true,
  set_is_vim = true,
  kitten = 'kitten',
}

---@type KittyNavigatorConfig
local config = vim.deepcopy(defaults)

--- Default path to the cache file holding the up to date KITTY_LISTEN_ON value.
---@return string
local function default_listen_on_file()
  local cache = os.getenv('XDG_CACHE_HOME') or (os.getenv('HOME') .. '/.cache')
  return cache .. '/kitty/listen_on'
end

--- Parse the up to date kitty remote control address.
---
--- Prefers the cache file (refreshed by the SSH RemoteCommand on every
--- connection) over the KITTY_LISTEN_ON env var, which is frozen at the value
--- captured when the persistent session was first created.
---@return string|nil
local function kitty_listen_on()
  local path = config.listen_on_file or default_listen_on_file()
  local fh = io.open(path, 'r')
  if fh then
    local val = fh:read('*l')
    fh:close()
    if val and val ~= '' then
      return val
    end
  end
  local env = os.getenv('KITTY_LISTEN_ON')
  if env and env ~= '' then
    return env
  end
  return nil
end

--- Build a `kitten @` argv with the correct kitty remote control address.
---@param args string[]
---@return string[]
local function kitty_cmd(args)
  local cmd = { config.kitten, '@' }
  local to = kitty_listen_on()
  if to then
    vim.list_extend(cmd, { '--to', to })
  end
  vim.list_extend(cmd, args)
  return cmd
end

--- Move within nvim's splits; if already at the edge, ask kitty to focus the
--- neighboring OS window/pane. `neighbor:` matches against the server-side
--- active window (not the frozen KITTY_WINDOW_ID), so no env override is
--- needed. Never raises if remote control is unreachable.
---@param direction 'h'|'j'|'k'|'l'
function M.navigate(direction)
  -- If we're not at the edge, move inside nvim
  if vim.fn.winnr() ~= vim.fn.winnr('1' .. direction) then
    vim.cmd('wincmd ' .. direction)
    return
  end

  local kitty_direction = ({ h = 'left', j = 'bottom', k = 'top', l = 'right' })[direction]
  local cmd = kitty_cmd({ 'focus-window', '--match', 'neighbor:' .. kitty_direction })

  -- Fire-and-forget kitty command
  pcall(vim.system, cmd)
end

--- Set the IS_VIM user var on the focused kitty window so kitty knows to pass
--- <C-hjkl> through to Neovim (via `--when-focus-on var:IS_VIM=true`).
---@param value 'true'|'false'
local function set_is_vim(value)
  pcall(vim.system, kitty_cmd({ 'set-user-vars', '--match', 'state:focused', 'IS_VIM=' .. value }))
end

--- Register the default <C-hjkl> navigation keymaps.
local function setup_keymaps()
  for _, dir in ipairs({ 'h', 'j', 'k', 'l' }) do
    vim.keymap.set('n', '<c-' .. dir .. '>', function()
      M.navigate(dir)
    end, { silent = true, desc = 'Kitty-aware window nav (' .. dir .. ')' })
  end
end

--- Register autocommands that set/unset the IS_VIM kitty user var.
local function setup_is_vim()
  local grp = vim.api.nvim_create_augroup('kitty-remote-session-navigator-is-vim', { clear = true })
  vim.api.nvim_create_autocmd({ 'VimEnter', 'VimResume' }, {
    group = grp,
    callback = function()
      set_is_vim('true')
    end,
  })
  vim.api.nvim_create_autocmd({ 'VimLeavePre', 'VimSuspend' }, {
    group = grp,
    callback = function()
      set_is_vim('false')
    end,
  })
end

--- Configure the plugin.
---@param opts? KittyNavigatorConfig
function M.setup(opts)
  config = vim.tbl_extend('force', vim.deepcopy(defaults), opts or {})

  if config.keymaps then
    setup_keymaps()
  end
  if config.set_is_vim then
    setup_is_vim()
  end
end

return M
