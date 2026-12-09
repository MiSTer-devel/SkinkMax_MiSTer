# /etc/bash.bashrc, which every interactive bash reads: a login shell
# through /etc/profile, the rest as they start (bash's SYS_BASHRC, as
# Debian builds it). What Ubuntu's ~/.bashrc sets, for every account.
[ -z "${PS1-}" ] && return
#
# The history, in ~/.bash_history: up to 1000 commands in a session and
# 2000 in the file, added to as each shell ends, not written over, with
# no duplicates in a row and none of the commands begun with a space.
HISTCONTROL=ignoreboth
HISTSIZE=1000
HISTFILESIZE=2000
shopt -s histappend
#
# LINES and COLUMNS kept to the terminal's size after each command.
shopt -s checkwinsize
#
# The prompt, user@host:dir$ , or # for root, the user and host in bright
# green, the directory in bright blue.
PS1='\[\033[01;32m\]\u@\h\[\033[00m\]:\[\033[01;34m\]\w\[\033[00m\]\$ '
#
# ls in colour on the terminal: directories bright blue, links bright
# cyan, programs bright green, and the rest of GNU ls's colours (sbase's
# ls, --color, patches/sbase/01-ls-colour.patch).
alias ls='ls --color=auto'
