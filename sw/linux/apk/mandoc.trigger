#!/bin/sh
# mandoc's trigger: apk runs it after any package's manual pages came or
# went, in /usr/share/man/man*; apropos and whatis's database, mandoc.db,
# made again
exec /usr/sbin/makewhatis /usr/share/man
