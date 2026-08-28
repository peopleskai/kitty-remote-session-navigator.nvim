--- kitty-remote-session-navigator.nvim
---
--- Seamless <C-hjkl> navigation between Neovim splits and kitty OS windows,
--- built to survive persistent remote sessions (ZMX, tmux, ...) where the
--- KITTY_LISTEN_ON environment variable goes stale after re-attaching.
---
--- Instead of trusting the (possibly stale) KITTY_LISTEN_ON env var, we read
--- the current kitty remote-control address from a cache file that the SSH
--- RemoteCommand refreshes on every connection. The file is scoped per session
--- so concurrent sessions to the same host do not overwrite each other's
--- address. See the README for the SSH and kitty configuration this plugin
--- expects.

local M = {}

---@class KittyNavigatorConfig
---@field listen_on_file? string Path to the cache file holding the fresh KITTY_LISTEN_ON value.
---@field session_key? string|false Suffix that scopes the cache file to this session. nil = read $ZMX_SESSION, false = no suffix.
---@field keymaps? boolean Whether to register the default <C-hjkl> keymaps (default: true).
---@field set_is_vim? boolean Whether to set the IS_VIM kitty user var on focus (default: true).
---@field kitten? string Name/path of the kitten executable (default: 'kitten').
---@field watch? boolean Whether to watch the cache file for address changes (default: true).
---@field check_interval? integer Minimum ms between cache-file re-reads on editor events (default: 1000).

---@type KittyNavigatorConfig
local defaults = {
	listen_on_file = nil, -- resolved lazily to $XDG_CACHE_HOME/kitty/listen_on-<session_key>
	session_key = nil, -- resolved lazily from $ZMX_SESSION
	keymaps = true,
	set_is_vim = true,
	kitten = "kitten",
	watch = true,
	check_interval = 1000,
}

---@type KittyNavigatorConfig
local config = vim.deepcopy(defaults)

--- Mutable runtime state.
---@type { address: string|nil, is_vim_for: string|false|nil, last_check: integer, focused: boolean|nil, watcher: uv.uv_fs_event_t|nil }
local state = {
	address = nil, -- last known good remote-control address
	is_vim_for = nil, -- address for which IS_VIM=true was last asserted
	last_check = 0, -- vim.uv.now() of the last cache-file read
	focused = nil, -- nil = unknown (no focus event seen yet), assume focused
	watcher = nil,
}

--- Key that scopes the cache file to this persistent session.
---
--- The remote-control address is per SSH *connection*: kitty's ssh kitten asks
--- OpenSSH for a dynamic remote port (`-R 0:<local socket>`) and exports it as
--- `tcp:localhost:<port>`, so every concurrent session has a different one, and
--- a port dies with the connection that opened it. A single shared cache file
--- therefore means the newest connection clobbers it for everybody, pointing
--- every other session at a port that disappears when that one connection
--- drops. Suffixing the file with a stable per-session key keeps each session
--- reading only its own address.
---
--- `$ZMX_SESSION` is the natural key: it is set inside the session, and unlike
--- the address it never changes across re-attaches. The SSH `RemoteCommand`
--- must write to the matching file name (see the README).
---@return string|nil
local function session_key()
	local key = config.session_key
	if key == false then
		return nil
	end
	if key == nil then
		key = os.getenv("ZMX_SESSION")
	end
	if not key or key == "" then
		return nil
	end
	-- A key is a file-name component, never a path.
	return (key:gsub("/", "_"))
end

--- Default path to the cache file holding the up to date KITTY_LISTEN_ON value.
---@return string
local function default_listen_on_file()
	local cache = os.getenv("XDG_CACHE_HOME") or (os.getenv("HOME") .. "/.cache")
	local path = cache .. "/kitty/listen_on"
	local key = session_key()
	if key then
		path = path .. "-" .. key
	end
	return path
end

---@return string
local function listen_on_file()
	return config.listen_on_file or default_listen_on_file()
end

--- Path of the cache file this Neovim reads. Handy for verifying that the SSH
--- `RemoteCommand` writes to the same place.
---@return string
function M.listen_on_file()
	return listen_on_file()
end

--- Read the first non-empty line of a file.
---@param path string
---@return string|nil
local function read_first_line(path)
	local fh = io.open(path, "r")
	if not fh then
		return nil
	end
	local val = fh:read("*l")
	fh:close()
	if not val then
		return nil
	end
	val = vim.trim(val)
	if val == "" then
		return nil
	end
	return val
end

--- Build a `kitten @` argv with the given kitty remote control address.
---@param args string[]
---@param address? string|nil
---@return string[]
local function kitty_cmd(args, address)
	local cmd = { config.kitten, "@" }
	if address then
		vim.list_extend(cmd, { "--to", address })
	end
	vim.list_extend(cmd, args)
	return cmd
end

--- Set the IS_VIM user var on the focused kitty window so kitty knows to pass
--- <C-hjkl> through to Neovim (via `--when-focus-on var:IS_VIM=true`).
---@param value 'true'|'false'
local function set_is_vim(value)
	local args = { "set-user-vars", "--match", "state:focused", "IS_VIM=" .. value }
	pcall(vim.system, kitty_cmd(args, state.address))
end

--- Re-assert IS_VIM=true if it has not been set for the current address.
---
--- A changed address means a new SSH connection, hence a new kitty OS window
--- with no IS_VIM user var on it. Only asserted while we believe we hold focus,
--- because `state:focused` would otherwise mark somebody else's window as Vim.
local function ensure_is_vim()
	if not config.set_is_vim then
		return
	end
	if state.focused == false then
		return
	end
	local key = state.address or false
	if state.is_vim_for == key then
		return
	end
	set_is_vim("true")
	state.is_vim_for = key
end

--- Resolve the up to date kitty remote control address.
---
--- Prefers the cache file (refreshed by the SSH RemoteCommand on every
--- connection) over the KITTY_LISTEN_ON env var, which is frozen at the value
--- captured when the persistent session was first created. A momentarily empty
--- or missing cache file (the RemoteCommand truncates before writing) falls
--- back to the last known good address rather than to the stale env var.
---@param force? boolean Skip the throttle and re-read the file now.
---@return string|nil
local function sync_address(force)
	if not force then
		local now = vim.uv.now()
		if now - state.last_check < config.check_interval then
			return state.address
		end
		state.last_check = now
	else
		state.last_check = vim.uv.now()
	end

	local addr = read_first_line(listen_on_file())
	if not addr then
		local env = os.getenv("KITTY_LISTEN_ON")
		if env and env ~= "" then
			addr = env
		end
	end

	if addr and addr ~= state.address then
		state.address = addr
		-- New endpoint means a new kitty OS window: its IS_VIM var is unset.
		state.is_vim_for = nil
	end

	return state.address
end

--- Re-read the cache file and re-assert IS_VIM if the address changed.
---@param force? boolean Skip the throttle (default: true).
function M.refresh(force)
	sync_address(force ~= false)
	ensure_is_vim()
end

--- Move within nvim's splits; if already at the edge, ask kitty to focus the
--- neighboring OS window/pane. `neighbor:` matches against the server-side
--- active window (not the frozen KITTY_WINDOW_ID), so no env override is
--- needed. Never raises if remote control is unreachable.
---@param direction 'h'|'j'|'k'|'l'
function M.navigate(direction)
	-- If we're not at the edge, move inside nvim
	if vim.fn.winnr() ~= vim.fn.winnr("1" .. direction) then
		vim.cmd("wincmd " .. direction)
		return
	end

	local address = sync_address(true)

	local kitty_direction = ({ h = "left", j = "bottom", k = "top", l = "right" })[direction]
	local cmd = kitty_cmd({ "focus-window", "--match", "neighbor:" .. kitty_direction }, address)

	-- Fire-and-forget kitty command
	pcall(vim.system, cmd)
end

--- Register the default <C-hjkl> navigation keymaps.
local function setup_keymaps()
	for _, dir in ipairs({ "h", "j", "k", "l" }) do
		vim.keymap.set("n", "<c-" .. dir .. ">", function()
			M.navigate(dir)
		end, { silent = true, desc = "Kitty-aware window nav (" .. dir .. ")" })
	end
end

--- Watch the cache file's directory so a reconnect is noticed immediately,
--- even if the user never touches the keyboard afterwards. Watching the
--- directory (rather than the file) survives the file being replaced instead of
--- rewritten in place.
---@param group integer
local function setup_watch(group)
	local path = listen_on_file()
	local dir = vim.fs.dirname(path)
	local name = vim.fs.basename(path)

	local handle = vim.uv.new_fs_event()
	if not handle then
		return
	end

	local ok = handle:start(dir, {}, function(err, filename)
		if err then
			return
		end
		if filename and filename ~= name then
			return
		end
		vim.schedule(function()
			M.refresh(true)
		end)
	end)

	if not ok then
		-- Directory does not exist yet (or the platform refused the watch); the
		-- editor-event poll below still catches the change.
		handle:close()
		return
	end

	state.watcher = handle
	vim.api.nvim_create_autocmd("VimLeavePre", {
		group = group,
		callback = function()
			if state.watcher then
				state.watcher:stop()
				state.watcher:close()
				state.watcher = nil
			end
		end,
	})
end

--- Register autocommands that keep the address and the IS_VIM kitty user var
--- in sync with the current SSH connection.
local function setup_autocmds()
	local grp = vim.api.nvim_create_augroup("kitty-remote-session-navigator", { clear = true })

	vim.api.nvim_create_autocmd("FocusLost", {
		group = grp,
		callback = function()
			state.focused = false
		end,
	})

	-- VimEnter/VimResume cover a fresh or un-suspended Neovim. FocusGained is the
	-- usual signal after re-attaching a persistent session.
	vim.api.nvim_create_autocmd({ "VimEnter", "VimResume", "FocusGained" }, {
		group = grp,
		callback = function(ev)
			if ev.event == "FocusGained" then
				state.focused = true
			end
			M.refresh(true)
		end,
	})

	-- Fallback for terminals/multiplexers that swallow focus reporting: any
	-- keystroke that reaches Neovim triggers a throttled re-check.
	vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI", "CursorHold", "BufEnter" }, {
		group = grp,
		callback = function()
			M.refresh(false)
		end,
	})

	if config.set_is_vim then
		vim.api.nvim_create_autocmd({ "VimLeavePre", "VimSuspend" }, {
			group = grp,
			callback = function()
				sync_address(true)
				set_is_vim("false")
				state.is_vim_for = nil
			end,
		})
	end

	if config.watch then
		setup_watch(grp)
	end
end

--- Configure the plugin.
---@param opts? KittyNavigatorConfig
function M.setup(opts)
	config = vim.tbl_extend("force", vim.deepcopy(defaults), opts or {})

	state.address = nil
	state.is_vim_for = nil
	state.last_check = 0
	state.focused = nil

	if config.keymaps then
		setup_keymaps()
	end

	setup_autocmds()
end

return M
