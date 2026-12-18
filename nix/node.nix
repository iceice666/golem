# Golem's node on NixOS (spec: 節點與工作階段). Deploy it with Colmena from
# the user's own Nix repo:
#
#   imports = [ golem.nixosModules.node ];
#   sops.secrets.golem-node-token = { };
#   services.golem-node = {
#     enable = true;
#     name = "framework";
#     core = "wss://golem.example.org/node";
#     tokenFile = config.sops.secrets.golem-node-token.path;
#     folders = [ "/home/brian/code" ];
#   };
#
# Then log in once as the node's user:
#   sudo -u golem-node -H claude login
#
# The node runs as its own OS user. systemd makes the whole file system
# read-only to it except its home and the folders. /home, /root and
# /run/user are replaced by empty folders, with only the folders mounted
# back in, so the people's own files cannot be read. The folders get an
# ACL for that user. The token is passed as a systemd credential, so the
# secret file can stay root's.
#
# Known gaps (not yet handled):
# - Sessions run as the node's own user, so a session can read the node's
#   token (in /run/credentials) and kill the node. Someone who gets the
#   token can connect in its place: the core then says the node connected
#   from a new connection. The fix is a second user for the sessions.
# - The node's home is writable (Claude keeps its login and sessions
#   there), so a session can change ~/.bashrc, which every later session in
#   every folder reads.
# - A session can change what the next session in the same folder runs
#   (the folder's .claude/settings.json, .git/hooks): the people who work
#   in that folder run those too. Give the node its own checkouts if that
#   matters.
# - Outside /home, files that others may read can be read.
#
# Not tested on a NixOS machine yet: written and evaluated on macOS.
{ config, lib, pkgs, ... }:

let
  cfg = config.services.golem-node;
  credential = "/run/credentials/golem-node.service/token";
  configFile = import ./node-config.nix {
    inherit pkgs cfg;
    tokenPath = credential;
  };
in
{
  options.services.golem-node = import ./node-options.nix { inherit lib pkgs; };

  config = lib.mkIf cfg.enable {
    users.users.${cfg.user} = {
      isSystemUser = true;
      group = cfg.user;
      home = cfg.home;
      createHome = true;
      shell = pkgs.bashInteractive;
    };
    users.groups.${cfg.user} = { };

    systemd.tmpfiles.rules =
      map (f: "A+ ${f} - - - - u:${cfg.user}:rwX,d:u:${cfg.user}:rwX") cfg.folders;

    systemd.services.golem-node = {
      description = "Golem node";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      path = [ cfg.claude.package pkgs.git pkgs.bash pkgs.coreutils ] ++ cfg.extraPackages;
      environment.HOME = cfg.home;
      serviceConfig = {
        User = cfg.user;
        Group = cfg.user;
        ExecStart = "${lib.getExe cfg.package} --config ${configFile}";
        LoadCredential = [ "token:${cfg.tokenFile}" ];
        Restart = "always";
        RestartSec = 5;
        # Only the home and the folders can be written, and the people's
        # homes are empty but for the folders. ("-": a folder that is not
        # there yet does not stop the node.)
        ProtectSystem = "strict";
        ProtectHome = "tmpfs";
        BindPaths = map (p: "-${p}") ([ cfg.home ] ++ cfg.folders);
        ReadWritePaths = map (p: "-${p}") ([ cfg.home ] ++ cfg.folders);
        ProtectProc = "invisible";
        TasksMax = 1024;
        PrivateTmp = true;
        NoNewPrivileges = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
      };
    };
  };
}
