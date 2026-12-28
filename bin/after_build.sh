#!/usr/bin/env bash
# after_build.sh <name> <image> [<image> ...]  (2026-11-17; the general form of fo_/ha_/ig_after_build.sh, which were
# copies with the tags and the commit written in). Waits for the images, named as bin/image.sh names them
# (u250-b33-30984c4: card, tag, commit), then runs the card test on each that built (card_measure: checked + unchecked;
# a good image stays on the card, a bad one is replaced by the previous). Summary: ~/measure1080/<name>_after_build.txt, last line
# AFTER_BUILD_DONE, or AFTER_BUILD_INCOMPLETE (exit status 1) when an image was not there to test: a build that has left its queue
# without its line in ~/logs/u200-builds.log (killed, a power cut, or never started) is not waited for.
set -u
BIN=$(cd "$(dirname "$0")" && pwd)
[ $# -ge 2 ] || { echo "usage: after_build.sh <name> <card>-<tag>-<commit> [...]" >&2; exit 2; }
name=$1; shift
for i in "$@"; do [[ $i =~ ^[a-z][0-9]+-.+-[0-9a-f]{7,}$ ]] && "$BIN/../fpga/u200/card.sh" "${i%%-*}" field part > /dev/null 2>&1 || { echo "after_build.sh: '$i' is not an image's name (<card>-<tag>-<commit>, a card of fpga/u200/cards.txt)" >&2; exit 2; }; done
S=~/measure1080/${name}_after_build.txt; : > $S; missing=0
result() { awk -v i="$1" '$2 == i && $3 ~ /^rc=/ { l = $0 } END { if (l != "") print l; else exit 1 }' ~/logs/u200-builds.log; }      # its last line; not a note ("# ...") about it
queued() { "$HOME/ramq/bin/ramq" ps | awk -v n="${1#u200-}" '$3 == n { f = 1 } END { exit !f }'; }       # image.sh's name for the job: a U200's without the card
for i in "$@"; do
  gone=0
  while :; do
    if queued $i; then gone=0       # also when an earlier build of the name has its line already
    elif result $i >> $S; then break
    # twice, a minute apart: image.sh opens a ticket before it queues the job and reads the reports before it writes the line
    elif [ $((gone += 1)) -ge 2 ]; then echo "$i: BUILD GONE: not in ramq's queue and no line in ~/logs/u200-builds.log (killed, or never started); its log: $(tail -n 1 ~/logs/$i.log 2>&1 | cut -c1-200)" | tee -a $S >&2; break; fi
    sleep ${AFTER_BUILD_POLL:-60}
  done
  grep -h "^HOLD_ANCHOR" ~/openav1-synth/$i/vivado.log >> $S 2>/dev/null
  grep -h "^decoder: FBX" ~/logs/$i.log 2>/dev/null | tail -1 >> $S          # the configuration that was really built
done
while pgrep -f "card_measure.sh" > /dev/null; do sleep 30; done
for i in "$@"; do
  t=${i#*-}; t=${t%-*}; B=~/openav1-synth/$i/proj/u200.runs/impl_1/sys_wrapper.bit
  [[ $(result $i) == *" rc=0 "* ]] && [ -f $B ] || { echo "$i: no image to test" >> $S; missing=1; continue; }
  $BIN/card_measure.sh $B $t
  echo "---- $i" >> $S; grep -E "identical|UNCHECKED|unchecked|^== |CLIPS4K|PF_CARD|restored|kept|NOT GOOD|mismatch" ~/measure1080/pf_card_$t.txt | cut -c1-200 >> $S
  BLD=$(cat ~/openav1-synth/$i/.bld 2>/dev/null)
  if [ -n "$BLD" ]; then
    $BIN/vk comment "$BLD" "card: $(grep -E "^frames:|UNCHECKED|PF_CARD" ~/measure1080/pf_card_$t.txt | tr "\n" ";" | cut -c1-400)"
    # bit-exact: both clips ran, no picture differs, and pictures were in fact compared (a run that died early has
    # "identical: 0; differ: 0"; until 2026-11-19 the differ count matched a text decode.py never prints and was always 0)
    if grep -q PF_CARD_DONE ~/measure1080/pf_card_$t.txt && [ "$(grep -cE "^frames:" ~/measure1080/pf_card_$t.txt)" = 2 ] && ! grep -E "^frames:" ~/measure1080/pf_card_$t.txt | grep -qvE "identical: [1-9][0-9]*; differ: 0$"; then $BIN/vk label "$BLD" card:bit-exact; else $BIN/vk label "$BLD" card:differs-or-aborted; fi
  fi
done
[ $missing = 0 ] || { echo "AFTER_BUILD_INCOMPLETE $(date -Is)" >> $S; exit 1; }
echo "AFTER_BUILD_DONE $(date -Is)" >> $S
