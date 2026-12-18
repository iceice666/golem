# The options of a node, shared by the NixOS module (node.nix) and the
# nix-darwin module (node-darwin.nix). These are the node's permissions, set
# when it is deployed (spec: 節點與工作階段): neither the core nor the
# assistant can change them.
{ lib, pkgs }:

{
  enable = lib.mkEnableOption "Golem's node (golem-node)";

  package = lib.mkOption {
    type = lib.types.package;
    default = pkgs.callPackage ./node-package.nix { };
    description = "The golem-node program.";
  };

  name = lib.mkOption {
    type = lib.types.strMatching "[a-z0-9-]{1,40}";
    description = ''
      The machine's name, the same as its table in the core's config
      (`[nodes.<name>]`). Only for the logs: the core knows the node by its
      token.
    '';
  };

  user = lib.mkOption {
    type = lib.types.str;
    default = "golem-node";
    description = ''
      The OS user that runs the node. It reads the token; the sessions,
      which run as `sessionUser`, cannot.
    '';
  };

  home = lib.mkOption {
    type = lib.types.str;
    default = "/var/lib/golem-node";
    description = "The node user's home.";
  };

  sessionUser = lib.mkOption {
    type = lib.types.str;
    default = "golem-session";
    description = ''
      The OS user the sessions run as (through sudo, with one rule for two
      programs). It gets the folders below. It needs its own Claude login,
      once: `sudo -u golem-session -H claude login`.
    '';
  };

  sessionHome = lib.mkOption {
    type = lib.types.str;
    default = "/var/lib/golem-session";
    description = "The sessions' home: their Claude login and settings live here.";
  };

  core = lib.mkOption {
    type = lib.types.str;
    example = "wss://golem.example.org/node";
    description = ''
      The core's address. The token crosses the network: use wss://, or
      ws:// to a loopback address only.
    '';
  };

  tokenFile = lib.mkOption {
    type = lib.types.str;
    example = "/run/secrets/golem-node-token";
    description = ''
      The node's token, 32 characters or more, the same as in the core's
      `[nodes.<name>] token_file`. Keep it out of the Nix store: use
      sops-nix (`sops.secrets.golem-node-token`).
    '';
  };

  folders = lib.mkOption {
    type = lib.types.listOf lib.types.str;
    example = [ "/home/brian/code" ];
    description = ''
      The folders sessions may run in, and below. The sessions' user gets
      read and write access to them (ACLs); the node's user gets only `x`
      on folders, to check the paths it is given.
    '';
  };

  maxRuns = lib.mkOption {
    type = lib.types.ints.positive;
    default = 4;
    description = "How many sessions may run at once.";
  };

  claude = {
    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.claude-code;
      description = "The Claude Code CLI.";
    };
    permissionMode = lib.mkOption {
      type = lib.types.str;
      default = "bypassPermissions";
      description = ''
        The CLI's permission mode. The OS user and its folders are the
        limit; inside them a session has a shell.
      '';
    };
    tools = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "Read" "Write" "Edit" "Glob" "Grep" "Bash" ];
      description = "The CLI's built-in tools the sessions may use.";
    };
    model = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = "A model, or empty for the CLI's default.";
    };
  };

  extraPackages = lib.mkOption {
    type = lib.types.listOf lib.types.package;
    default = [ ];
    description = "More programs on the sessions' PATH (git and a shell are there).";
  };
}
