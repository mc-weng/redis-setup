#!/bin/bash -p
case "$-" in *p*) ;; *) exec /bin/bash -p "$0" "$@" ;; esac
set +x
exec /usr/bin/python3 -I "${0%/*}/rotation.py" sentinel "$@"
