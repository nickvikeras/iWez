# Sourced by the session scripts with ROOT set to the repository root. Fills the machine-specific
# settings the environment leaves unset (local.env.example lists them) from two optional files, in
# this order: $ROOT/local.env (this checkout only, gitignored), then
# ${XDG_CONFIG_HOME:-$HOME/.config}/iwez/local.env (shared by every checkout on this machine). Each
# line has the form `: "${VAR:=value}"`, so the environment wins over both files and the
# checkout's file wins over the shared one.
for local_env_file in "$ROOT/local.env" "${XDG_CONFIG_HOME:-$HOME/.config}/iwez/local.env"; do
	[ ! -f "$local_env_file" ] || . "$local_env_file"
done
unset local_env_file
