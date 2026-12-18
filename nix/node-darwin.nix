# Golem's node on macOS, with nix-darwin. The same options as node.nix:
#
#   imports = [ golem.darwinModules.node ];
#   services.golem-node = {
#     enable = true;
#     name = "m5pro";
#     core = "wss://golem.example.org/node";
#     tokenFile = "/run/secrets/golem-node-token";   # readable by the user
#     folders = [ "/Users/brian/code" ];
#     uid = 550;
#   };
#
# Then log in once as the node's user:
#   sudo -u golem-node -H claude login
#
# macOS has no systemd sandbox: the node's own OS user and the ACLs are the
# limit. The folders get an ACL for that user (on what is there when the
# system is switched, and inherited by new files); their parents get
# `search`, so the way to them can be passed. The token file must be
# readable by the user (sops-nix: set its owner), because launchd has no
# credentials.
#
# Known gaps (not yet handled), more than on NixOS:
# - With `search` on the parents, a session can read any file in them that
#   others may read, by its name: in a home folder, that is most of it.
#   Keep the folders outside your home (e.g. /Users/Shared/code) if that
#   matters.
# - Sessions run as the node's user: they can read its token and kill it.
# - If the node is killed with SIGKILL, its sessions go on (launchd does not
#   stop their process groups).
#
# Not tested on a nix-darwin machine yet: written on macOS, parsed only.
{ config, lib, pkgs, ... }:

let
  cfg = config.services.golem-node;
  configFile = import ./node-config.nix {
    inherit pkgs cfg;
    tokenPath = cfg.tokenFile;
  };
  parents = folder:
    let
      parts = lib.filter (p: p != "") (lib.splitString "/" folder);
      upTo = n: "/" + lib.concatStringsSep "/" (lib.take n parts);
    in
    map upTo (lib.range 1 (lib.length parts - 1));
  allParents = lib.unique (lib.concatMap parents cfg.folders);
  q = lib.escapeShellArg;
  rw = "list,search,add_file,add_subdirectory,delete_child,read,write,append,readattr,writeattr,readextattr,writeextattr,readsecurity,file_inherit,directory_inherit";
in
{
  options.services.golem-node = (import ./node-options.nix { inherit lib pkgs; }) // {
    uid = lib.mkOption {
      type = lib.types.int;
      description = "The user's id (nix-darwin makes only users it knows by id).";
    };
    gid = lib.mkOption {
      type = lib.types.int;
      default = cfg.uid;
      defaultText = lib.literalExpression "config.services.golem-node.uid";
      description = "The user's group id.";
    };
  };

  config = lib.mkIf cfg.enable {
    users.knownUsers = [ cfg.user ];
    users.knownGroups = [ cfg.user ];
    users.groups.${cfg.user} = { gid = cfg.gid; };
    users.users.${cfg.user} = {
      uid = cfg.uid;
      gid = cfg.gid;
      home = cfg.home;
      createHome = true;
      shell = "/bin/bash";
      isHidden = true;
    };

    system.activationScripts.postActivation.text = ''
      # golem-node: its folders and the way to them.
      ${lib.concatMapStrings (p: ''
        if ! /bin/ls -led ${q p} | /usr/bin/grep -q "user:${cfg.user} allow search"; then
          /bin/chmod +a ${q "user:${cfg.user} allow search"} ${q p}
        fi
      '') allParents}
      ${lib.concatMapStrings (f: ''
        if ! /bin/ls -led ${q f} | /usr/bin/grep -q "user:${cfg.user} allow list"; then
          /bin/chmod -R +a ${q "user:${cfg.user} allow ${rw}"} ${q f}
        fi
      '') cfg.folders}
    '';

    launchd.daemons.golem-node.serviceConfig = {
      Label = "org.golem.node";
      ProgramArguments = [ (lib.getExe cfg.package) "--config" "${configFile}" ];
      UserName = cfg.user;
      GroupName = cfg.user;
      RunAtLoad = true;
      KeepAlive = true;
      # Its own home: launchd opens the log as the node's user.
      StandardErrorPath = "${cfg.home}/golem-node.log";
      EnvironmentVariables = {
        HOME = cfg.home;
        PATH = lib.makeBinPath ([ cfg.claude.package pkgs.git pkgs.bash pkgs.coreutils ] ++ cfg.extraPackages) + ":/usr/bin:/bin";
      };
    };
  };
}
