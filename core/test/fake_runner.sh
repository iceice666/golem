#!/bin/sh
# Stands in for `sudo -n -u golem-session --` in the node's tests: writes
# what it got to $FAKE_DIR/runner.txt, then runs it as the same user.
printf '%s\n' "$*" >> "${FAKE_DIR:?}/runner.txt"
exec "$@"
