// The RTL's own checks from a random start (TS_XINIT with tb/test_dec_host_inter.py; K60-293): what $fatal and $error do in place of Verilator's vl_stop.
// At time 0 registers, inputs and the clock are random and nothing has been reset: a check that fires says nothing and is only counted. When the bench lets the
// reset go it sets TS_XINIT_ARMED in its environment, which is this process's; from then on a check that fires ends the run, as always.
#include "verilated.h"
#include <cstdlib>
void vl_stop(const char* filename, int linenum, const char* hier) VL_MT_UNSAFE {
    static long early = 0; static bool armed = false;
    if (getenv("TS_CHECKS_COUNT")) { if (early++ < 5) VL_PRINTF("TS_CHECKS_COUNT: %s:%d fired, the run goes on\n", filename, linenum); return; }
    if (!armed && getenv("TS_XINIT_ARMED")) { armed = true; VL_PRINTF("TS_XINIT: the checks count from here on; %ld fired before the end of the reset\n", early); }
    if (!armed) { early++; Verilated::threadContextp()->errorCount(0); return; }      // the count would make the finished run's exit status 1
    if (Verilated::threadContextp()->gotFinish()) return;
    vl_fatal(filename, linenum, hier, "Verilog $stop");
}
