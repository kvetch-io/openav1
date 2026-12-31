#!/usr/bin/env bash
# image_line.sh <image directory> <rc>: the result of an image build as bin/image.sh writes it into ~/logs/u200-builds.log, without the date, name and options:
#   rc=0 WNS .. TNS .. failing .. WHS .. WPWS .. MET|NOT-MET     from the routed design's report
#   rc=1 STOPPED after place_design: WNS -16.296 ns, limit -2.0 NOT-MET       ended by fpga/u200/slack_gate.tcl; the worst path is in the image's log
# The reason stands in front: who reads the log cuts its lines short (WF-116).
r=$1/impl_timing.rpt; s=$1/proj/u200.runs/impl_1/slack_gate.txt
if [ "$2" != 0 ] && [ -f "$s" ]; then echo "rc=$2 STOPPED $(sed -n '1s/^SLACK_GATE STOP \([^|]*[^| ]\) *|.*/\1/p' "$s") NOT-MET"; exit; fi
n=$(grep -A6 "Design Timing Summary" "$r" 2>/dev/null | tail -1 | awk '{print "WNS",$1,"TNS",$2,"failing",$3,"WHS",$5,"WPWS",$9}')
echo "rc=$2 $n $(grep -q "All user specified timing constraints are met" "$r" 2>/dev/null && echo MET || echo NOT-MET)"
