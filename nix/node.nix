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
# Then log in once as the sessions' user:
#   sudo -u golem-session -H claude login
#
# The node runs as its own OS user, and the sessions as another one, through
# sudo (see node-session.nix): a session cannot read the node's token or
# signal the node, and the program that stops sessions runs as root, so they
# cannot signal it either. Sessions start with no_new_privs (setpriv), so
# setuid programs (su, crontab, sudo) give them nothing. systemd makes the
# whole file system read-only to the node and its sessions except the two
# homes and the folders. /home, /root and
# /run/user are replaced by empty folders, with only the folders mounted
# back in, so the people's own files cannot be read. The folders get an
# ACL for the sessions' user. The token is passed as a systemd credential:
# only the node's user can read it. Sudo needs the unit without
# NoNewPrivileges, so the settings that turn it on are left out.
#
# Known gaps (not yet handled):
# - The sessions' home is writable (Claude keeps its login and sessions
#   there), so a session can change ~/.bashrc, which every later session in
#   every folder reads.
# - A session can change what the next session in the same folder runs
#   (the folder's .claude/settings.json, .git/hooks): the people who work
#   in that folder run those too. Give the node its own checkouts if that
#   matters.
# - Outside /home, files that others may read can be read.
# - The sessions share the unit's TasksMax with the node: a session that
#   uses them all keeps the node from starting the kill program until some
#   end (the run's time limit still ends it on the core's side).
# - Upgrading from a version that gave golem-node rwX on the folders leaves
#   those ACL entries; remove them once (setfacl -R -x u:golem-node,
#   -d -x).
#
# Not tested on a NixOS machine yet: written and evaluated on macOS.
{ config, lib, pkgs, ... }:

let
  cfg = config.services.golem-node;
  credential = "/run/credentials/golem-node.service/token";
  session = import ./node-session.nix {
    inherit pkgs lib cfg;
    pgrep = "${pkgs.procps}/bin/pgrep";
    pkill = "${pkgs.procps}/bin/pkill";
    ps = "${pkgs.procps}/bin/ps";
    noNewPrivs = [ "${pkgs.util-linux}/bin/setpriv" "--no-new-privs" ];
  };
  sudo = "/run/wrappers/bin/sudo";
  configFile = import ./node-config.nix {
    inherit pkgs cfg sudo session;
    tokenPath = credential;
  };
  writable = [ cfg.home cfg.sessionHome ] ++ cfg.folders;
in
{
  options.services.golem-node = import ./node-options.nix { inherit lib pkgs; };

  config = lib.mkIf cfg.enable {
    # The homes hold the logins and settings: a session that could write
    # them through a folder could change every later session.
    assertions = map
      (h: {
        assertion = !lib.any (f: h == f || lib.hasPrefix (lib.removeSuffix "/" f + "/") h) cfg.folders;
        message = "services.golem-node.folders must not hold ${h}";
      })
      [ cfg.home cfg.sessionHome ]
    ++ [{
      # The node runs its two programs through sudo, as a user not in wheel.
      assertion = !config.security.sudo.execWheelOnly;
      message = "services.golem-node needs security.sudo.execWheelOnly = false";
    }];

    users.users.${cfg.user} = {
      isSystemUser = true;
      group = cfg.user;
      home = cfg.home;
      createHome = true;
    };
    users.groups.${cfg.user} = { };
    users.users.${cfg.sessionUser} = {
      isSystemUser = true;
      group = cfg.sessionUser;
      home = cfg.sessionHome;
      createHome = true;
      shell = pkgs.bashInteractive;
    };
    users.groups.${cfg.sessionUser} = { };

    # The node may run the session program as the sessions' user and the
    # kill program as root, and nothing else (it chooses the session
    # program's arguments, so it can run anything as the sessions' user:
    # it is the more trusted of the two). Without a pty, so a run keeps its process group and
    # its pipes.
    security.sudo.enable = true;
    security.sudo.extraRules = [
      {
        users = [ cfg.user ];
        runAs = cfg.sessionUser;
        commands = [{ command = "${session.claude}"; options = [ "NOPASSWD" ]; }];
      }
      {
        users = [ cfg.user ];
        runAs = "root";
        commands = [{ command = "${session.kill}"; options = [ "NOPASSWD" ]; }];
      }
    ];
    security.sudo.extraConfig = ''
      Defaults!${session.claude} !use_pty
      Defaults!${session.kill} !use_pty
    '';

    systemd.tmpfiles.rules =
      map
        (f: "A+ ${f} - - - - u:${cfg.sessionUser}:rwX,d:u:${cfg.sessionUser}:rwX,u:${cfg.user}:--X,d:u:${cfg.user}:--X")
        cfg.folders;

    systemd.services.golem-node = {
      description = "Golem node";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      environment.HOME = cfg.home;
      serviceConfig = {
        User = cfg.user;
        Group = cfg.user;
        ExecStart = "${lib.getExe cfg.package} --config ${configFile}";
        LoadCredential = [ "token:${cfg.tokenFile}" ];
        Restart = "always";
        RestartSec = 5;
        # Only the homes and the folders can be written, and the people's
        # homes are empty but for the folders. ("-": a folder that is not
        # there yet does not stop the node.) The sessions run inside this
        # too.
        ProtectSystem = "strict";
        ProtectHome = "tmpfs";
        BindPaths = map (p: "-${p}") writable;
        ReadWritePaths = map (p: "-${p}") writable;
        ProtectProc = "invisible";
        TasksMax = 1024;
        PrivateTmp = true;
        ProtectControlGroups = true;
        # Not NoNewPrivileges, nor ProtectKernelTunables, ProtectKernelModules
        # and the others that turn it on (systemd.exec(5)): sudo needs it off.
      };
    };
  };
}
