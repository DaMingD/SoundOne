#!/bin/zsh
cd "${0:A:h}" || exit 1
export PATH=/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin
exec /usr/bin/python3 -B admin.py --open
