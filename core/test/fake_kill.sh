#!/bin/sh
# Stands in for the node's kill command in the tests: writes what it got to
# $FAKE_DIR/kill.txt. `group N` stops that group, as the real one does;
# `all` only writes, since here the sessions run as the user who runs the
# tests.
printf '%s\n' "$*" >> "${FAKE_DIR:?}/kill.txt"
case "$1" in
  group)
    case "$2" in *[!0-9]*|'') exit 2 ;; esac
    kill -KILL -- "-$2" 2>/dev/null
    ;;
esac
exit 0
