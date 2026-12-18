# The node's config file, from the module's options. `tokenPath` is where
# the running node reads the token.
{ pkgs, cfg, tokenPath }:

(pkgs.formats.toml { }).generate "golem-node.toml" {
  name = cfg.name;
  core = cfg.core;
  token_file = tokenPath;
  folders = cfg.folders;
  max_runs = cfg.maxRuns;
  claude = {
    command = "${cfg.claude.package}/bin/claude";
    permission_mode = cfg.claude.permissionMode;
    tools = cfg.claude.tools;
    model = cfg.claude.model;
  };
}
