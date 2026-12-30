// chip_mems: a yosys pass for the chip measurement (bin/chip_synth.sh). Every memory ($mem_v2, after
// `memory -nomap`) of at least -min_bits bits is taken out of the logic and replaced by an instance of a blackbox
// macro of its own (csram_<n> for a RAM, crom_<n> for a ROM: no write port and an initial content), so that a
// 100-kbit array is counted as a memory (bits, ports) and never as flip-flops. Smaller arrays, and arrays with an
// asynchronous read port (the FPGA's LUT RAM idiom, which no compiled SRAM offers), are left for memory_map
// (flip-flops and muxes, counted as logic). One line per memory goes to the -report file:
//   kind name module memid width depth bits rd_sync rd_async wr rd_rst ports_detail one_port (1: read and write share the address)
// The macro's pins, per read port i: R<i>_CLK R<i>_EN R<i>_A R<i>_Q (an asynchronous read port has R<i>_A and
// R<i>_Q only), per write port j: W<j>_CLK W<j>_EN (one enable a bit) W<j>_A W<j>_D.
// What the macro does (tools/chip_power.py's mem_models says it in Verilog): with R<i>_EN the clock edge takes the word as it was before that
// edge's writes into R<i>_Q, which holds it until the next read; of two writes to one bit the port with the higher number wins. Nothing else.
// What yosys has put into a port beyond that is built around the macro in logic (K60-288; until then it was dropped without a word):
// - write-through (an array the RTL reads without a clock at a registered address, or a bypass beside the read): the written word in flip-flops, the
//   comparison of the addresses, a multiplexer behind the read. Report column wt_bits: the bits so bypassed, over the ports;
// - a reset or a start value of the read register: a flip-flop that says "reset", a multiplexer. Column rd_rst: the ports that had one.
// A property that is still there afterwards, or cannot be built, ends the run with an error.
#include "kernel/yosys.h"
#include "kernel/mem.h"
#include "kernel/ff.h"

USING_YOSYS_NAMESPACE
PRIVATE_NAMESPACE_BEGIN

struct ChipMemsPass : public Pass {
	ChipMemsPass() : Pass("chip_mems", "replace large memories by blackbox macros and report every memory") {}
	void help() override {
		log("\n    chip_mems [-min_bits N] [-min_ratio R] [-async_macros] [-report FILE] [selection]\n");
		log("    chip_mems -mark_small [-min_bits N] [-min_ratio R] [-wide FILE]   only mark the small ones (attribute chip_small)\n\n");
		log("Memories ($mem_v2) of at least N bits (default 1024) become blackbox macros csram_<n> / crom_<n>.\n");
		log("An array with an asynchronous read port stays logic unless -async_macros.\n");
		log("Every memory, kept or replaced, is written as one line of FILE.\n\n");
	}
	void execute(std::vector<std::string> args, RTLIL::Design *design) override {
		int min_bits = 1024;
		double min_ratio = 0;
		std::string wide;
		// an array that is mostly ports: fewer than -min_ratio stored bits for each data pin (reads and writes together, enables not counted). As a macro it would be
		// a row of pins with nothing behind it (K60-297: itx2d's 32 x 32 valid bits with 1,600). A ROM is judged by its bits alone
		auto pins = [](Mem &mem) { int n = 0; for (auto &rp : mem.rd_ports) n += rp.data.size(); for (auto &wp : mem.wr_ports) n += wp.data.size(); return n; };
		// (one read without a clock is no macro in any case and stays as it is, "flops-async")
		auto ports = [](Mem &mem) {
			std::string d;
			for (auto &rp : mem.rd_ports) d += stringf("sR%dx%d ", (int)rp.addr.size(), (int)rp.data.size());
			for (auto &wp : mem.wr_ports) d += stringf("W%dx%d ", (int)wp.addr.size(), (int)wp.data.size());
			return d; };
		auto clocked = [](Mem &mem) { for (auto &rp : mem.rd_ports) if (!rp.clk_enable) return false; return true; };
		auto too_wide = [&](Mem &mem) { return !mem.wr_ports.empty() && clocked(mem) && mem.width * mem.size < min_ratio * pins(mem); };
		bool async_macros = false, mark_small = false;
		std::string report;
		size_t argidx;
		for (argidx = 1; argidx < args.size(); argidx++) {
			if (args[argidx] == "-min_bits" && argidx + 1 < args.size()) { min_bits = atoi(args[++argidx].c_str()); continue; }
			if (args[argidx] == "-min_ratio" && argidx + 1 < args.size()) { min_ratio = atof(args[++argidx].c_str()); continue; }
			if (args[argidx] == "-wide" && argidx + 1 < args.size()) { wide = args[++argidx]; continue; }
			if (args[argidx] == "-report" && argidx + 1 < args.size()) { report = args[++argidx]; continue; }
			if (args[argidx] == "-async_macros") { async_macros = true; continue; }
			if (args[argidx] == "-mark_small") { mark_small = true; continue; }
			break;
		}
		extra_args(args, argidx, design);
		log_header(design, "Executing CHIP_MEMS pass (min_bits %d).\n", min_bits);
		if (mark_small) {
			// only set the attribute chip_small on every memory under min_bits, for "memory_map a:chip_small": an
			// array of output registers (q[c][i] <= mem[ra]) is itself a memory to yosys, and the large memory's read
			// is then registered by a memory write, which memory_dff does not merge; mapped to flip-flops first,
			// the registers are flip-flops and the read becomes synchronous
			int k = 0, k2 = 0;
			std::ofstream wf;
			if (!wide.empty()) { wf.open(wide); wf << "module\tmemid\twidth\tdepth\tbits\tdata_pins\tports\n"; }
			for (auto module : design->selected_modules())
				for (auto &mem : Mem::get_selected_memories(module)) {
					int bits = mem.width * mem.size;
					if (!mem.cell || (bits >= min_bits && !too_wide(mem))) continue;
					mem.cell->set_bool_attribute(ID(chip_small)); k++;
					if (bits < min_bits) continue;
					k2++;
					if (wf.is_open()) wf << log_id(module) << "\t" << log_id(mem.memid) << "\t" << mem.width << "\t" << mem.size << "\t" << bits << "\t" << pins(mem) << "\t" << ports(mem) << "\n";
				}
			log("chip_mems -mark_small: %d memories marked, %d of them of %d bits or more with fewer than %g bits for each data pin\n", k, k2, min_bits, min_ratio);
			return;
		}
		std::ofstream rf;
		if (!report.empty()) {
			rf.open(report);
			rf << "kind\tname\tmodule\tmemid\twidth\tdepth\tbits\trd_sync\trd_async\twr\trd_rst\tports\tone_port\twt_bits\n";
		}
		int n = 0, wt_macros = 0, wt_all = 0, rst_all = 0;
		for (auto module : design->selected_modules()) {
			if (module->get_blackbox_attribute()) continue;
			SigMap sigmap(module);
			FfInitVals initvals(&sigmap, module);
			for (auto &mem : Mem::get_selected_memories(module)) {
				int bits = mem.width * mem.size;
				int rs = 0, ra = 0, rst = 0, wt = 0;
				std::string detail;
				for (auto &rp : mem.rd_ports) {
					if (rp.clk_enable) rs++; else ra++;
					if (rp.clk_enable && (rp.arst != State::S0 || rp.srst != State::S0 || !rp.init_value.is_fully_undef())) rst++;
					bool t = false;
					for (int j = 0; j < (int)mem.wr_ports.size(); j++) t = t || (rp.clk_enable && rp.transparency_mask[j]);
					if (t) wt += rp.data.size();
					detail += stringf("%sR%dx%d", rp.clk_enable ? "s" : "a", (int)rp.addr.size(), (int)rp.data.size()) + " ";
				}
				for (auto &wp : mem.wr_ports)
					detail += stringf("W%dx%d", (int)wp.addr.size(), (int)wp.data.size()) + " ";
				bool rom = mem.wr_ports.empty();
				// a compiled memory with one port: its one read and one write share clock and address (rtl/sram_1rw.sv, K60-265)
				bool one = mem.rd_ports.size() == 1 && mem.wr_ports.size() == 1 && rs == 1 && mem.rd_ports[0].clk == mem.wr_ports[0].clk &&
					mem.rd_ports[0].addr == mem.wr_ports[0].addr;
				// a macro only when every read port is synchronous: an asynchronous read (the FPGA's LUT RAM) is not
				// what a compiled SRAM or ROM does, so such an array stays logic (flip-flops and read muxes, or the
				// ROM's function as gates) at its full cost, and is listed apart ("flops-async" / "rom-logic")
				// (-async_macros: those too, as if the RTL were changed to read them synchronously: the other bound)
				bool take = bits >= min_bits && (ra == 0 || async_macros) && !too_wide(mem);
				std::string name = take ? stringf("%s_%d", rom ? "crom" : "csram", n++) : std::string("-");
				std::string kind = take ? (rom ? "ROM" : "SRAM") : rom ? "rom-logic" : (bits < min_bits ? "flops" : too_wide(mem) ? "flops-wide" : "flops-async");
				if (rf.is_open())
					rf << kind << "\t" << name << "\t" << log_id(module) << "\t" << log_id(mem.memid) << "\t" << mem.width << "\t"
					   << mem.size << "\t" << bits << "\t" << rs << "\t" << ra << "\t" << mem.wr_ports.size() << "\t" << rst << "\t" << detail << "\t" << (one ? 1 : 0) << "\t" << (take ? wt : 0) << "\n";
				log("  %s %s %s: %d x %d = %d bits, %d sync read, %d async read, %d write -> %s\n", log_id(module), log_id(mem.memid),
				    kind.c_str(), mem.width, mem.size, bits, rs, ra, (int)mem.wr_ports.size(), name.c_str());
				if (!take) continue;
				auto refuse = [&](const char *what) { log_error("chip_mems: %s %s: %s, which the macro does not have\n", log_id(module), log_id(mem.memid), what); };
				if (mem.start_offset != 0) refuse("the first address is not 0");
				if (!rom)
					for (auto &in : mem.inits)
						if (!in.data.is_fully_undef() && !in.en.is_fully_zero()) refuse("a start content in a memory that is written");
				for (auto &wp : mem.wr_ports)
					if (!wp.clk_enable) refuse("a write without a clock");
				for (int j = 0; j < (int)mem.wr_ports.size(); j++)
					for (int i = j + 1; i < (int)mem.wr_ports.size(); i++)
						if (mem.wr_ports[j].priority_mask[i]) refuse("a lower write port with priority over a higher one");
				// first the write-through, whose multiplexer lies inside the reset's
				for (int i = 0; i < (int)mem.rd_ports.size(); i++) {
					if (!mem.rd_ports[i].clk_enable) continue;
					for (int j = 0; j < (int)mem.wr_ports.size(); j++)
						if (mem.rd_ports[i].transparency_mask[j]) mem.emulate_transparency(j, i, &initvals);
					mem.emulate_reset(i, true, true, true, &initvals);
				}
				for (auto &rp : mem.rd_ports) {
					if (!rp.clk_enable) continue;
					for (int j = 0; j < (int)mem.wr_ports.size(); j++)
						if (rp.transparency_mask[j]) refuse("write-through");
					if (rp.arst != State::S0 || rp.srst != State::S0) refuse("a reset of the read register");
					if (!rp.init_value.is_fully_undef()) refuse("a start value of the read register");
				}
				if (wt) wt_macros++;
				wt_all += wt; rst_all += rst;
				// a ROM's content beside the report, for whoever simulates the netlist (tools/chip_lockstep.py): <name>.hex, a word a line
				if (rom && !report.empty()) {
					Const init = mem.get_init_data();
					std::ofstream hf(report.substr(0, report.find_last_of('/') + 1) + name + ".hex");
					for (int a = 0; a < mem.size; a++) {
						std::string w;
						for (int d = (mem.width - 1) / 4; d >= 0; d--) {
							int v = 0;
							for (int b = 0; b < 4 && 4 * d + b < mem.width; b++) v |= (init[a * mem.width + 4 * d + b] == State::S1) << b;
							w += "0123456789abcdef"[v];
						}
						hf << w << "\n";
					}
				}
				// the macro: a blackbox module of its own
				RTLIL::IdString mname = RTLIL::escape_id(name);
				RTLIL::Module *bb = design->addModule(mname);
				bb->set_bool_attribute(ID::blackbox);
				RTLIL::Cell *c = module->addCell(NEW_ID_SUFFIX(name), mname);
				int pid = 1;
				auto pin = [&](const std::string &pn, const RTLIL::SigSpec &sig, bool out) {
					RTLIL::Wire *w = bb->addWire(RTLIL::escape_id(pn), sig.size());
					w->port_id = pid++;
					if (out) w->port_output = true; else w->port_input = true;
					c->setPort(RTLIL::escape_id(pn), sig);
				};
				for (int i = 0; i < (int)mem.rd_ports.size(); i++) {
					auto &rp = mem.rd_ports[i];
					if (rp.clk_enable) {
						RTLIL::SigSpec ck = rp.clk;
						if (!rp.clk_polarity) ck = module->Not(NEW_ID, ck);
						pin(stringf("R%d_CLK", i), ck, false);
						pin(stringf("R%d_EN", i), rp.en, false);
					}
					pin(stringf("R%d_A", i), rp.addr, false);
					pin(stringf("R%d_Q", i), rp.data, true);
				}
				for (int j = 0; j < (int)mem.wr_ports.size(); j++) {
					auto &wp = mem.wr_ports[j];
					RTLIL::SigSpec ck = wp.clk;
					if (wp.clk_enable && !wp.clk_polarity) ck = module->Not(NEW_ID, ck);
					pin(stringf("W%d_CLK", j), ck, false);
					pin(stringf("W%d_EN", j), wp.en, false);
					pin(stringf("W%d_A", j), wp.addr, false);
					pin(stringf("W%d_D", j), wp.data, false);
				}
				bb->fixup_ports();
				mem.remove();
			}
		}
		log("chip_mems: %d memories replaced by macros; built around them: write-through of %d bits (%d macros), resets of %d read ports\n", n, wt_all, wt_macros, rst_all);
	}
} ChipMemsPass;

PRIVATE_NAMESPACE_END
