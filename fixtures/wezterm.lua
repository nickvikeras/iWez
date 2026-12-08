-- Config for THROWAWAY iWez mux servers only (DESIGN §9 "Throwaway-server safety"); it never
-- reads anything from the user's own configuration. scripts/throwaway.sh copies this file into
-- its 0700 /tmp/iwez-<name> directory and starts
--   env -u WEZTERM_UNIX_SOCKET HOME=$D/home XDG_RUNTIME_DIR=$D/runtime \
--     wezterm-mux-server --config-file $D/wezterm.lua
-- The socket is placed next to the copied file, so each throwaway directory gets its own socket.
local wezterm = require 'wezterm'

local dir = wezterm.config_dir
if not (dir:match('^/tmp/iwez%-[^/]+$') or dir:match('^/private/tmp/iwez%-[^/]+$')) then
  error('iWez throwaway config must be loaded from /tmp/iwez-<name>/wezterm.lua, not from ' .. dir)
end

return {
  unix_domains = { { name = 'iwez-throwaway', socket_path = dir .. '/sock' } },
  default_prog = { '/bin/bash', '--noprofile', '--norc' },
  -- The geometry of a typical real coding-agent pane on a desktop host (149x61).
  initial_cols = 149,
  initial_rows = 61,
  scrollback_lines = 3500,
  check_for_updates = false,
  automatically_reload_config = false,
}
