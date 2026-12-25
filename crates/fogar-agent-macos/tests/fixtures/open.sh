#!/bin/sh
# Stand-in for /usr/bin/open (src/app_opener.rs tests).
[ "$#" = 4 ] && [ "$1 $3 $4" = "-g --args --solo-aviso" ] && [ -z "$HOME" ] || exit 3
case "$2" in
*/Opens.app) exit 0 ;;
*/Hangs.app)
	echo $$ >"${2%/Hangs.app}/pid"
	exec sleep 30
	;;
*) exit 1 ;;
esac
