# The node's config file, from the module's options. `tokenPath` is where
# the running node reads the token, `sudo` the sudo program, and `session`
# the programs of node-session.nix.
{ pkgs, cfg, tokenPath, sudo, session }:

let
  runAs = [ sudo "-n" "-u" cfg.sessionUser "--" ];
  asRoot = [ sudo "-n" "-u" "root" "--" ];
in
(pkgs.formats.toml { }).generate "golem-node.toml" {
  name = cfg.name;
  core = cfg.core;
  token_file = tokenPath;
  folders = cfg.folders;
  max_runs = cfg.maxRuns;
  runner = runAs;
  kill_command = asRoot ++ [ "${session.kill}" ];
  claude = {
    command = "${session.claude}";
    permission_mode = cfg.claude.permissionMode;
    tools = cfg.claude.tools;
    model = cfg.claude.model;
  };
}
