// chip_gates: a yosys pass for the chip measurement (bin/chip_synth.sh --clock-gates). yosys' own `clockgate` makes one
// clock-gating cell for all flip-flops of an enable, however many (itx_unr: up to 592). A gate of that size does not
// exist: the pass splits each into gates of at most -max flip-flops, the bits in the order of their names, so that a
// word stays together (the placement would do better; it is not known here). Every gate drives its flip-flops directly.
// One line per module goes to the -report file: module, flip-flops, gated ones, enables, gates.
#include "kernel/yosys.h"
#include "kernel/sigtools.h"
#include <algorithm>
#include <fstream>

USING_YOSYS_NAMESPACE
PRIVATE_NAMESPACE_BEGIN

struct ChipGatesPass : public Pass {
	ChipGatesPass() : Pass("chip_gates", "split clock-gating cells by their number of flip-flops") {}
	void help() override {
		log("\n    chip_gates -cell NAME CLK GCLK [-max N] [-report FILE] [selection]\n\n");
		log("Every cell NAME (clock pin CLK, gated clock GCLK) with more than N (default 32) loads becomes several.\n\n");
	}
	void execute(std::vector<std::string> args, RTLIL::Design *design) override {
		int maxn = 32;
		std::string cell, pclk, pgclk, report;
		size_t argidx;
		for (argidx = 1; argidx < args.size(); argidx++) {
			if (args[argidx] == "-cell" && argidx + 3 < args.size()) { cell = args[++argidx]; pclk = args[++argidx]; pgclk = args[++argidx]; continue; }
			if (args[argidx] == "-max" && argidx + 1 < args.size()) { maxn = atoi(args[++argidx].c_str()); continue; }
			if (args[argidx] == "-report" && argidx + 1 < args.size()) { report = args[++argidx]; continue; }
			break;
		}
		extra_args(args, argidx, design);
		if (cell.empty() || maxn < 1) log_cmd_error("chip_gates needs -cell NAME CLK GCLK and -max of 1 or more.\n");
		log_header(design, "Executing CHIP_GATES pass (at most %d flip-flops a gate).\n", maxn);
		std::ofstream rf;
		if (!report.empty()) { rf.open(report); rf << "module\tflip_flops\tgated\tenables\tgates\n"; }
		RTLIL::IdString type = RTLIL::escape_id(cell), CLK = RTLIL::escape_id(pclk), GCLK = RTLIL::escape_id(pgclk);
		for (auto module : design->selected_modules()) {
			if (module->get_blackbox_attribute()) continue;
			SigMap sigmap(module);
			dict<RTLIL::SigBit, RTLIL::Cell*> gate;
			std::vector<RTLIL::Cell*> gates;
			for (auto c : module->cells())
				if (c->type == type) { gate[sigmap(c->getPort(GCLK)).as_bit()] = c; gates.push_back(c); }
			dict<RTLIL::Cell*, std::vector<std::pair<std::string, RTLIL::Cell*>>> loads;
			int ffs = 0, gated = 0, made = 0;
			for (auto c : module->cells()) {
				if (c->type == type) continue;
				// (a gated clock may go to nothing but the clock pin of a flip-flop: anything else is an error)
				bool ff = c->type.begins_with("$_") && c->type.str().find("DFF") != std::string::npos;
				if (ff) ffs++;
				for (auto &conn : c->connections()) {
					if (!c->input(conn.first)) continue;
					for (auto bit : sigmap(conn.second)) {
						auto it = gate.find(bit);
						if (it == gate.end()) continue;
						if (!ff || conn.first != ID::C) log_error("%s.%s: a gated clock goes to pin %s of a %s\n", log_id(module), log_id(c), log_id(conn.first), log_id(c->type));
						char key[32];
						SigBit q = sigmap(c->getPort(ID::Q).as_bit());
						snprintf(key, sizeof key, ".%08d", q.wire ? q.offset : 0);
						loads[it->second].push_back({(q.wire ? q.wire->name.str() : std::string()) + key + c->name.str(), c});
						gated++;
					}
				}
			}
			for (auto g : gates) {
				auto &l = loads[g];
				std::sort(l.begin(), l.end(), [](const std::pair<std::string, RTLIL::Cell*> &a, const std::pair<std::string, RTLIL::Cell*> &b) { return a.first < b.first; });
				int n = l.size(), k = (n + maxn - 1) / maxn;
				for (int i = 1; i < k; i++) {                    // (part 0 stays on the gate that is there; the parts are even)
					RTLIL::Cell *h = module->addCell(NEW_ID, g);
					RTLIL::Wire *w = module->addWire(NEW_ID);
					h->setPort(GCLK, w);
					for (int j = (long)n * i / k; j < (long)n * (i + 1) / k; j++) l[j].second->setPort(ID::C, w);
					made++;
				}
			}
			log("%s: %d flip-flops, %d of them on %d gates for %d enables\n", log_id(module), ffs, gated, int(gates.size()) + made, int(gates.size()));
			if (rf.is_open()) rf << log_id(module) << "\t" << ffs << "\t" << gated << "\t" << gates.size() << "\t" << gates.size() + made << "\n";
		}
	}
} ChipGatesPass;

PRIVATE_NAMESPACE_END
