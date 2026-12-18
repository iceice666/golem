# The two programs the node runs through sudo, so a session cannot read the
# node's token or stop the node:
# - claude, as the sessions' user (cfg.sessionUser): the Claude Code CLI with
#   the sessions' environment (sudo resets the node's, so it is set here).
#   `noNewPrivs`, when given (Linux: setpriv), keeps it and all it starts
#   from gaining rights through setuid programs (su, crontab, sudo).
# - kill, as root: `group <pgid>` stops the sessions' programs in that
#   process group, `all` stops every program of the sessions' user. It runs
#   as root so the sessions cannot stop or signal it; it touches only their
#   user's programs, and it repeats until none is left, so a program that
#   keeps forking does not get away.
{ pkgs, lib, cfg, pkill, pgrep, ps, noNewPrivs ? [ ] }:

let
  user = lib.escapeShellArg cfg.sessionUser;
in
{
  claude = pkgs.writeShellScript "golem-session-claude" ''
    export HOME=${lib.escapeShellArg cfg.sessionHome}
    export PATH=${lib.makeBinPath ([ cfg.claude.package pkgs.git pkgs.bash pkgs.coreutils ] ++ cfg.extraPackages)}:/usr/bin:/bin
    export DISABLE_AUTOUPDATER=1
    export CLAUDE_CODE_DISABLE_AUTO_MEMORY=1
    exec ${lib.escapeShellArgs noNewPrivs} ${cfg.claude.package}/bin/claude "$@"
  '';

  kill = pkgs.writeShellScript "golem-session-kill" ''
    set -u
    ps=${ps}
    case "''${1:-}" in
      group)
        case "''${2:-}" in ""|*[!0-9]*) exit 2 ;; esac
        [ "$2" -gt 1 ] || exit 2
        group=$2
        set -- -g "$group" -U ${user}
        ;;
      all)
        group=""
        set -- -U ${user}
        ;;
      *) exit 2 ;;
    esac
    n=0
    while :; do
      ${pgrep} "$@" >/dev/null 2>&1
      case $? in
        0) ;;
        1) break ;;
        *) exit 3 ;;
      esac
      ${pkill} -KILL "$@" 2>/dev/null
      n=$((n + 1))
      [ "$n" -lt 100 ] || break
      ${pkgs.coreutils}/bin/sleep 0.05
    done
    # The run's own sudo leads its group, as root. A session that stopped
    # itself can leave it stopped, never collecting its child; stop it too,
    # but only if it is a sudo whose parent is the node (who ran this
    # program through another sudo: the parent of this one's parent).
    if [ -n "$group" ]; then
      node=$("$ps" -o ppid= -p "$PPID" | ${pkgs.coreutils}/bin/tr -d " ")
      parent=$("$ps" -o ppid= -p "$group" 2>/dev/null | ${pkgs.coreutils}/bin/tr -d " ")
      name=$("$ps" -o comm= -p "$group" 2>/dev/null)
      if [ -n "$node" ] && [ "$parent" = "$node" ] && [ "''${name##*/}" = sudo ]; then
        kill -KILL "$group" 2>/dev/null
      fi
    fi
    [ "$n" -lt 100 ] || exit 1
    exit 0
  '';
}
