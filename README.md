# kitty-remote-session-navigator.nvim

Seamless `<C-h/j/k/l>` navigation between Neovim splits and
[kitty](https://sw.kovidgoyal.net/kitty/) inside **persistent remote
sessions** (ZMX, tmux, …) where kitty's `KITTY_LISTEN_ON` environment
variable goes stale after you re-attach.

## Background

The concepts here are based on
[knubie/vim-kitty-navigator](https://github.com/knubie/vim-kitty-navigator).

This plugin **expands that idea to remote persistent sessions**. When you SSH
into a machine and attach to a long-lived session manager (ZMX, tmux, …), the
`KITTY_LISTEN_ON` value is whatever it was when the session was _first created_.
After you detach and reconnect over a new SSH connection, kitty's remote-control
socket address changes, but the stale env var inside the persistent session
still points at the old one.

Instead of trusting the environment variable, read the **current**
`KITTY_LISTEN_ON` value from a small cache file that your SSH config refreshes on
every connection. This design should (not tested) work with any
session-persistence tool. **It is only tested for ZMX.**

## How it works

1. On every SSH connection, a `RemoteCommand` writes the connection's real
   `KITTY_LISTEN_ON` value into `~/.cache/kitty/listen_on-<session>`.
2. Neovim reads that file (not the env var) to discover the current
   remote-control address, then talks to kitty via `kitten @ --to <address>`.
3. `<C-hjkl>` first tries to move between Neovim splits. At the edge of the
   Neovim window it asks kitty to `focus-window` the neighbor in that direction.
4. Neovim advertises focus to kitty by setting an `IS_VIM=true` user var on the
   focused kitty window, so kitty passes `<C-hjkl>` through to Neovim rather
   than handling them itself.
5. The cache file is watched for changes. When the address changes — i.e. you
   reconnected — Neovim re-sets `IS_VIM=true`, this time on the _new_ kitty OS
   window.

### One cache file per session

The remote-control address is per SSH **connection**, not per host. kitty's ssh
kitten asks OpenSSH for a _dynamic_ remote port and exports it to the remote
shell:

```go
cmcmd = append(cmcmd, "-R", "0:"+listen_on, "-O", "forward")
...
cd.listen_on = "tcp:localhost:" + strconv.Itoa(port)
```

So the cache file is suffixed with a stable per-session key, taken from
`$ZMX_SESSION` by default. Unlike the address, the session name survives
re-attaching.

## Requirements

- Neovim 0.10+ (uses `vim.system`).
- kitty with remote control enabled.
- `kitten` available on `$PATH`.

## Setup

### 1. kitty configuration

In your `kitty.conf`, enable remote control and wire up the navigation keys:

```conf
allow_remote_control yes
listen_on unix:/tmp/kitty

# Move between kitty windows with ctrl+h/j/k/l
map ctrl+h neighboring_window left
map ctrl+j neighboring_window down
map ctrl+k neighboring_window up
map ctrl+l neighboring_window right

# When focus is on a Neovim window, pass the keys through to Neovim instead
map --when-focus-on var:IS_VIM=true ctrl+h
map --when-focus-on var:IS_VIM=true ctrl+j
map --when-focus-on var:IS_VIM=true ctrl+k
map --when-focus-on var:IS_VIM=true ctrl+l
```

### 2. Forward remote control over SSH

To control the _local_ kitty from a _remote_ Neovim, use kitty's `ssh` kitten
with remote control forwarding enabled. In your kitty `ssh.conf`:

```conf
forward_remote_control yes
```

and connect with `kitten ssh <host>` (not plain `ssh`). See the kitty docs:

- <https://sw.kovidgoyal.net/kitty/kittens/ssh/>
- <https://sw.kovidgoyal.net/kitty/kittens/ssh/#opt-kitten-ssh.forward_remote_control>

### 3. SSH `RemoteCommand` to refresh the cache file

This is the piece that works around the stale `KITTY_LISTEN_ON` in a persistent
session. In your `~/.ssh/config`:

```sshconfig
Host <alias>.*
  # <your remote config>

  RemoteCommand (mkdir -p ~/.cache/kitty; echo $KITTY_LISTEN_ON > ~/.cache/kitty/listen_on-%k; zmx attach %k)
  ControlPath ~/.ssh/cm-%r@%h:%p
  ControlMaster auto
  ControlPersist 10m
```

### 4. Install the plugin

Using [vim.pack](https://neovim.io/doc/user/pack.html) (Neovim 0.12+):

```lua
vim.pack.add({ 'https://github.com/peopleskai/kitty-remote-session-navigator.nvim' })
require('kitty-remote-session-navigator').setup()
```

Using [lazy.nvim](https://github.com/folke/lazy.nvim):

```lua
{
  'peopleskai/kitty-remote-session-navigator.nvim',
  config = function()
    require('kitty-remote-session-navigator').setup()
  end,
}
```

## Configuration

`setup()` accepts an optional table. Defaults shown:

```lua
require('kitty-remote-session-navigator').setup({
  -- Path to the cache file holding the fresh KITTY_LISTEN_ON value. Defaults to
  -- $XDG_CACHE_HOME/kitty/listen_on-<session_key> (or ~/.cache/kitty/...).
  -- Setting this explicitly ignores session_key.
  listen_on_file = nil,

  -- Suffix that scopes the cache file to this persistent session, so concurrent
  -- sessions do not overwrite each other's address. nil reads $ZMX_SESSION;
  -- false disables the suffix, giving one file shared by every session.
  session_key = nil,

  -- Register the default <C-h/j/k/l> navigation keymaps.
  keymaps = true,

  -- Set the IS_VIM kitty user var on focus so kitty passes <C-hjkl> through.
  set_is_vim = true,

  -- Name/path of the kitten executable.
  kitten = 'kitten',

  -- Watch the cache file for reconnects (address changes) via vim.uv fs_event.
  watch = true,

  -- Minimum ms between cache-file re-reads triggered by ordinary editor events.
  check_interval = 1000,
})
```

### Custom keymaps

Set `keymaps = false` and wire the keys yourself:

```lua
local nav = require('kitty-remote-session-navigator')
nav.setup({ keymaps = false })

for _, dir in ipairs({ 'h', 'j', 'k', 'l' }) do
  vim.keymap.set('n', '<c-' .. dir .. '>', function()
    nav.navigate(dir)
  end, { silent = true, desc = 'Kitty-aware window nav (' .. dir .. ')' })
end
```

## API

| Function              | Description                                                                                                                                                |
| --------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `setup(opts)`         | Configure the plugin and register keymaps/autocommands.                                                                                                    |
| `navigate(direction)` | Move `'h'`/`'j'`/`'k'`/`'l'`: to the adjacent Neovim split, or to the neighboring kitty window at the edge.                                                |
| `refresh(force)`      | Re-read the cache file and re-assert `IS_VIM` if the address changed. Call manually after an unusual reconnect; `force = false` respects `check_interval`. |
| `listen_on_file()`    | Resolved path of the cache file this Neovim reads. Use it to confirm the SSH `RemoteCommand` writes to the same place.                                     |

## Credits

- [knubie/vim-kitty-navigator](https://github.com/knubie/vim-kitty-navigator) —
  the original kitty navigation plugin these concepts are based on.

## License

MIT
