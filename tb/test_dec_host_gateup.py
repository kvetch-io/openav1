"""Power-up and reset with the decoder asleep, for tools/gate_powerup.py (K60-289): every register starts random (TS_XINIT), the gate's two are
put to "asleep" at time 0 (GATE_ASLEEP=1), aresetn is low for UP_RST clocks; then the decoder stands idle for UP_IDLE clocks, so that it falls asleep
again (with +gate_open it does not), and aresetn is low for UP_RST clocks once more. Nothing is judged here: the traces are compared."""
import os
import cocotb
from cocotb.triggers import Timer

R, IDLE = int(os.environ.get("UP_RST", "40")), int(os.environ.get("UP_IDLE", "40"))


@cocotb.test()
async def up(dut):
    dut.clk.value = 0; dut.aresetn.value = 0
    for s in ("s_axi_awaddr", "s_axi_awvalid", "s_axi_wdata", "s_axi_wstrb", "s_axi_wvalid", "s_axi_bready", "s_axi_araddr", "s_axi_arvalid", "s_axi_rready",
              *(p + n for p in ("m_axi_", "m_rf_axi_", "m_rf2_axi_") for n in ("arready", "rvalid", "rdata", "rresp", "rlast")),
              *(p + n for p in ("m_axi_", "m_rf_axi_") for n in ("awready", "wready", "bvalid", "bresp"))):
        getattr(dut, s).value = 0
    asleep = os.environ.get("GATE_ASLEEP") == "1"
    dut.u_gate.shut.value = int(asleep); dut.u_gate.n.value = int(dut.u_gate.HOLD.value) if asleep else 0
    await Timer(5, "ns")
    seen = []
    for k in range(2 * R + IDLE):
        if k in (R, R + IDLE):
            dut.aresetn.value = int(k == R)
        await Timer(2, "ns")
        seen.append(int(dut.dec_shut.value))
        dut.clk.value = 1; await Timer(5, "ns")              # rises at 10 k + 7 ns
        dut.clk.value = 0; await Timer(3, "ns")
    dut._log.info(f"asleep before the first edge {seen[0]}, before the second reset {seen[R + IDLE - 1]}, clocks asleep {sum(seen)}")
