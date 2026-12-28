# dock.sh, sourced: the tools of the LibreLane container (OpenROAD, OpenSTA), started so that they end with the script that uses them.
#   dock [docker options] -- <command>
# Whatever ends the script: docker starts the container outside our process group and ramq's control group, so ramq's SIGKILL left
# OpenROAD running on its own (WF-86). The tool's shell holds the container's stdin, a pipe that only this script can write to: when
# the script is gone it closes, and the shell kills the tool. Hence 8>&- on whatever the script runs in the background.
# The cidfile has ramq count the container's memory as the job's.
exec 8<> <(:); exec 7< /dev/fd/8
dock() {
  local o=(); while [ "$1" != -- ]; do o+=("$1"); shift; done; shift
  docker run --rm --init -i ${RAMQ_CIDS:+--cidfile "$RAMQ_CIDS/$(basename "$0" .sh)-$BASHPID-$RANDOM"} --user "$(id -u):$(id -g)" "${o[@]}" ghcr.io/librelane/librelane:3.0.14 \
    sh -c 'exec 3<&0; { cat <&3 > /dev/null; kill -KILL $$; } & exec "$@" 3<&- < /dev/null' sh "$@" <&7 7<&- 8>&-
}
