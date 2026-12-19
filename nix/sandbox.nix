# The sandbox for the assistant's runs (spec: 後端的隔離).
#
# - The backend runs as its own OS user, with its own Claude config folder.
#   That folder holds the model login and nothing else.
# - nftables lets that user reach only the model API and the Golem core.
#   Everything else it sends out is refused, so a shell command cannot carry
#   data out in an address. DNS is refused too: a name lookup can carry data.
#   The model API's names are pinned in /etc/hosts instead (`pinnedHosts`).
#
# Known gaps (not yet handled):
# - DNS can still carry data out. nftables does not see Unix sockets, and on
#   NixOS glibc asks nscd (on by default) or systemd-resolved through one.
#   Those run as other users, so the rule above does not match them, and they
#   look up any name that is not in /etc/hosts. The fix is to run the backend
#   in its own network namespace (a systemd unit with PrivateNetwork= and a
#   proxy to the model API); that is not written yet.
# - All runs share one OS user, so a run with the shell can read and change
#   the workspaces of other sessions.
# - sudo resets the environment, so `[backend.env]` of the core does not reach
#   the backend; set what it needs in the wrapper below.
# - The core user may start the backend as that user through sudo, and only
#   through one wrapper program.
#
# Use it from the NixOS config of the machine that runs the core:
#
#   imports = [ ./golem/nix/sandbox.nix ];
#   services.golem-sandbox = {
#     enable = true;
#     coreUser = "golem";
#     claude = pkgs.claude-code;
#     allowedAddresses = [ ... ];   # see the option below
#   };
#
# and in the core's config (golem.toml):
#
#   [backend]
#   runner = ["sudo", "-n", "-u", "golem-agent", "--"]
#   claude = "/run/current-system/sw/bin/golem-agent-claude"
#   workspaces = "/var/lib/golem/work"
#   allow_shell = true
#
# Log in once as the sandbox user:
#   sudo -u golem-agent golem-agent-claude /login
#
# Not tested yet: written on macOS, where this cannot run.
{ config, lib, pkgs, ... }:

let
  cfg = config.services.golem-sandbox;
  wrapper = pkgs.writeShellScriptBin "golem-agent-claude" ''
    export CLAUDE_CONFIG_DIR=${lib.escapeShellArg cfg.configDir}
    export DISABLE_AUTOUPDATER=1
    # sudo drops the core's environment, so the run's settings are set here.
    export CLAUDE_CODE_DISABLE_AUTO_MEMORY=1
    exec ${lib.getExe cfg.claude} "$@"
  '';
  v4 = builtins.filter (a: !(lib.hasInfix ":" a)) cfg.allowedAddresses;
  v6 = builtins.filter (a: lib.hasInfix ":" a) cfg.allowedAddresses;
  set = name: type: addrs:
    lib.optionalString (addrs != [ ]) ''
      set ${name} {
        type ${type}
        flags interval
        elements = { ${lib.concatStringsSep ", " addrs} }
      }
    '';
in
{
  options.services.golem-sandbox = {
    enable = lib.mkEnableOption "the sandbox user for Golem's assistant runs";

    user = lib.mkOption {
      type = lib.types.str;
      default = "golem-agent";
      description = "The OS user that the backend runs as.";
    };

    coreUser = lib.mkOption {
      type = lib.types.str;
      description = "The OS user that runs the Golem core. It may start the backend as the sandbox user.";
    };

    claude = lib.mkOption {
      type = lib.types.package;
      description = "The Claude Code package.";
    };

    configDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/golem-agent/claude";
      description = "CLAUDE_CONFIG_DIR of the sandbox user. Only the model login is kept here.";
    };

    workspaces = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/golem/work";
      description = ''
        The core makes one folder per session here, and the backend works in it.
        Both users share the group `golem-work`. Run the core with UMask=0007,
        so the folders it makes stay writable for the group.
      '';
    };

    corePort = lib.mkOption {
      type = lib.types.port;
      default = 8741;
      description = "The port of the core's tool server (step 3), on localhost.";
    };

    pinnedHosts = lib.mkOption {
      type = lib.types.attrsOf (lib.types.listOf lib.types.str);
      default = { };
      example = { "160.79.104.10" = [ "api.anthropic.com" ]; };
      description = ''
        Entries for /etc/hosts (networking.hosts), so the backend can find the
        model API without DNS. Use the same addresses as `allowedAddresses`.
      '';
    };

    allowedAddresses = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "160.79.104.0/23" ];
      description = ''
        Addresses (or CIDR ranges) that the sandbox user may reach on port 443:
        the model API, and the addresses that `claude` needs for login and to
        renew its credentials. nftables cannot match host names, so list the
        addresses. Capture the real connections of one run once and list them
        here (spec: 後端的隔離). With an empty list, only the core is
        reachable.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    users.groups.golem-work = { };
    users.users.${cfg.user} = {
      isSystemUser = true;
      group = cfg.user;
      extraGroups = [ "golem-work" ];
      home = "/var/lib/golem-agent";
      createHome = true;
    };
    users.groups.${cfg.user} = { };
    users.users.${cfg.coreUser}.extraGroups = [ "golem-work" ];

    # The core keeps its prompt files in `<workspaces>.prompts`, and the
    # OpenAI backend its workspaces and sessions in `<workspaces>.openai`.
    # Only the core user can open them, so the sandbox user cannot plant
    # links there. Their parent must not be writable by the sandbox user.
    systemd.tmpfiles.rules = [
      "d ${cfg.configDir} 0700 ${cfg.user} ${cfg.user} -"
      "d ${cfg.workspaces} 2770 ${cfg.coreUser} golem-work -"
      "d ${cfg.workspaces}.prompts 0700 ${cfg.coreUser} - -"
      "d ${cfg.workspaces}.openai 0700 ${cfg.coreUser} - -"
    ];

    networking.hosts = cfg.pinnedHosts;

    environment.systemPackages = [ wrapper ];

    security.sudo.extraRules = [
      {
        users = [ cfg.coreUser ];
        runAs = cfg.user;
        commands = [
          {
            command = "${wrapper}/bin/golem-agent-claude";
            options = [ "NOPASSWD" ];
          }
          {
            command = "/run/current-system/sw/bin/golem-agent-claude";
            options = [ "NOPASSWD" ];
          }
        ];
      }
    ];

    networking.nftables.enable = true;
    networking.nftables.tables.golem-sandbox = {
      family = "inet";
      content = ''
        ${set "allowed4" "ipv4_addr" v4}
        ${set "allowed6" "ipv6_addr" v6}
        chain output {
          type filter hook output priority 0; policy accept;
          meta skuid != "${cfg.user}" accept
          ct state established,related accept
          oif "lo" tcp dport ${toString cfg.corePort} accept
          ${lib.optionalString (v4 != [ ]) "ip daddr @allowed4 tcp dport 443 accept"}
          ${lib.optionalString (v6 != [ ]) "ip6 daddr @allowed6 tcp dport 443 accept"}
          counter reject
        }
      '';
    };
  };
}
