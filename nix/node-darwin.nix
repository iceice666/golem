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
#     sessionUid = 551;
#   };
#
# Then log in once as the sessions' user:
#   sudo -u golem-session -H claude login
#
# The node runs as its own OS user, and the sessions as another one, through
# sudo (see node-session.nix); the program that stops sessions runs as root,
# so they cannot signal it. macOS has no
# systemd sandbox: the sessions' OS user and the ACLs are the limit. The
# folders get an ACL for the sessions' user (on what is there when the
# system is switched, and inherited by new files); their parents get
# `search`, so the way to them can be passed. The token file must be
# readable by the node's user only (sops-nix: owner golem-node, mode 0400),
# because launchd has no credentials.
#
# Known gaps (not yet handled), more than on NixOS:
# - With `search` on the parents, a session can read any file in them that
#   others may read, by its name: in a home folder, that is most of it.
#   Keep the folders outside your home (e.g. /Users/Shared/code) if that
#   matters.
# - If the node is killed with SIGKILL, its sessions go on until it starts
#   again (launchd does not stop their process groups; the node stops every
#   program of the sessions' user when it starts, and KeepAlive starts it).
# - No no_new_privs on macOS: a session can run setuid programs.
#
# Not tested on a nix-darwin machine yet: written on macOS, parsed only.
{ config, lib, pkgs, ... }:

let
  cfg = config.services.golem-node;
  session = import ./node-session.nix {
    inherit pkgs lib cfg;
    pgrep = "/usr/bin/pgrep";
    pkill = "/usr/bin/pkill";
    ps = "/bin/ps";
  };
  configFile = import ./node-config.nix {
    inherit pkgs cfg session;
    sudo = "/usr/bin/sudo";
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
  # "user:<u> allow <what>" on a path, once.
  allow = flags: u: what: p: ''
    if ! /bin/ls -led ${q p} | /usr/bin/grep -Eq ${q "user:${u} (inherited )?allow ${builtins.head (lib.splitString "," what)}"}; then
      /bin/chmod ${flags} +a ${q "user:${u} allow ${what}"} ${q p}
    fi
  '';
in
{
  options.services.golem-node = (import ./node-options.nix { inherit lib pkgs; }) // {
    uid = lib.mkOption {
      type = lib.types.int;
      description = "The node user's id (nix-darwin makes only users it knows by id).";
    };
    gid = lib.mkOption {
      type = lib.types.int;
      default = cfg.uid;
      defaultText = lib.literalExpression "config.services.golem-node.uid";
      description = "The node user's group id.";
    };
    sessionUid = lib.mkOption {
      type = lib.types.int;
      description = "The sessions' user's id.";
    };
    sessionGid = lib.mkOption {
      type = lib.types.int;
      default = cfg.sessionUid;
      defaultText = lib.literalExpression "config.services.golem-node.sessionUid";
      description = "The sessions' user's group id.";
    };
  };

  config = lib.mkIf cfg.enable {
    # The homes hold the logins and settings: a session that could write
    # them through a folder could change every later session.
    assertions = map
      (h: {
        assertion = !lib.any (f: h == f || lib.hasPrefix (lib.removeSuffix "/" f + "/") h) cfg.folders;
        message = "services.golem-node.folders must not hold ${h}";
      })
      [ cfg.home cfg.sessionHome ];

    users.knownUsers = [ cfg.user cfg.sessionUser ];
    users.knownGroups = [ cfg.user cfg.sessionUser ];
    users.groups.${cfg.user} = { gid = cfg.gid; };
    users.groups.${cfg.sessionUser} = { gid = cfg.sessionGid; };
    users.users.${cfg.user} = {
      uid = cfg.uid;
      gid = cfg.gid;
      home = cfg.home;
      createHome = true;
      shell = "/usr/bin/false";
      isHidden = true;
    };
    users.users.${cfg.sessionUser} = {
      uid = cfg.sessionUid;
      gid = cfg.sessionGid;
      home = cfg.sessionHome;
      createHome = true;
      shell = "/bin/bash";
      isHidden = true;
    };

    # The node may run the session program as the sessions' user and the
    # kill program as root, and nothing else. Without a pty, so a run keeps its process group and
    # its pipes.
    security.sudo.extraConfig = ''
      Defaults!${session.claude} !use_pty
      Defaults!${session.kill} !use_pty
      ${cfg.user} ALL=(${cfg.sessionUser}) NOPASSWD: ${session.claude}
      ${cfg.user} ALL=(root) NOPASSWD: ${session.kill}
    '';

    system.activationScripts.postActivation.text = ''
      # golem-node: its folders and the way to them.
      ${lib.concatMapStrings (p: allow "" cfg.sessionUser "search" p + allow "" cfg.user "search" p) allParents}
      ${lib.concatMapStrings (f: allow "-R" cfg.sessionUser rw f + allow "-R" cfg.user "search,directory_inherit" f) cfg.folders}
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
        PATH = "/usr/bin:/bin";
      };
    };
  };
}
