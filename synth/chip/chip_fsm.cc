// chip_fsm: a yosys pass for the chip flow (bin/chip_synth.sh, K60-293), between fsm_detect and fsm -nodetect. fsm gives a
// state register another code, one-hot. One without a reset can then power up in a state that the RTL does not have (no
// bit on, or several), which no simulation of the RTL shows. So
//   -keep M.R    register R of every module M (its name up to the first $) keeps the RTL's codes. A module M without a
//                wire R is an error; with -all so is an M.R whose module the design does not have
//   and every register that is still to be re-coded must have a reset: with the module's rst at 1 (aresetn at 0) and
//   everything else unknown, what it takes next is known in every bit. One that has none is an error, named.
// One line per register goes to the -report file: module, register, bits, what the reset gives or "none", kept or re-coded.
#include "kernel/yosys.h"
#include "kernel/sigtools.h"
#include "kernel/consteval.h"
#include <fstream>

USING_YOSYS_NAMESPACE
PRIVATE_NAMESPACE_BEGIN

struct ChipFsmPass : public Pass {
	ChipFsmPass() : Pass("chip_fsm", "state registers: keep the codes of some, demand a reset of the others") {}
	void help() override { log("\n    chip_fsm [-keep MODULE.REGISTER]... [-all] [-report FILE]\n\nSee the head of synth/chip/chip_fsm.cc.\n\n"); }

	// what the register takes next under reset; x where that hangs on anything else
	static RTLIL::Const after_reset(RTLIL::Module *module, RTLIL::Wire *wire, std::string &why) {
		SigMap sigmap(module);
		dict<RTLIL::SigBit, RTLIL::SigBit> next;
		for (auto cell : module->cells())
			if (cell->type == ID($dff)) {
				RTLIL::SigSpec q = sigmap(cell->getPort(ID::Q)), d = cell->getPort(ID::D);
				for (int i = 0; i < GetSize(q); i++) next[q[i]] = d[i];
			}
		RTLIL::SigSpec d;
		for (auto bit : sigmap(RTLIL::SigSpec(wire))) {
			if (!next.count(bit)) { why = "not a plain flip-flop in every bit"; return RTLIL::Const(RTLIL::State::Sx, wire->width); }
			d.append(next.at(bit));
		}
		ConstEval ce(module);
		bool any = false;
		for (auto &r : std::vector<std::pair<std::string, bool>>{{"\\rst", true}, {"\\aresetn", false}}) {
			RTLIL::Wire *w = module->wire(r.first);
			if (w && w->port_input && w->width == 1) { ce.set(w, RTLIL::Const(r.second ? RTLIL::State::S1 : RTLIL::State::S0, 1)); any = true; }
		}
		if (!any) { why = "the module has no input rst or aresetn"; return RTLIL::Const(RTLIL::State::Sx, wire->width); }
		while (true) {
			RTLIL::SigSpec value = d, undef;
			if (ce.eval(value, undef)) {
				if (!value.is_fully_def()) why = "its next value under reset hangs on something else";
				return value.as_const();
			}
			undef = sigmap(undef);
			undef.remove_const();
			undef.sort_and_unify();
			if (undef.empty()) { why = "its next value cannot be evaluated"; return RTLIL::Const(RTLIL::State::Sx, wire->width); }
			ce.set(undef, RTLIL::Const(RTLIL::State::Sx, GetSize(undef)));
		}
	}

	void execute(std::vector<std::string> args, RTLIL::Design *design) override {
		std::vector<std::pair<std::string, std::string>> keep;
		std::string report;
		bool all = false;
		size_t argidx;
		for (argidx = 1; argidx < args.size(); argidx++) {
			if (args[argidx] == "-all") { all = true; continue; }
			if (args[argidx] == "-report" && argidx + 1 < args.size()) { report = args[++argidx]; continue; }
			if (args[argidx] == "-keep" && argidx + 1 < args.size()) {
				std::string a = args[++argidx];
				size_t dot = a.find('.');
				if (dot == std::string::npos) log_cmd_error("chip_fsm: -keep %s is not MODULE.REGISTER.\n", a.c_str());
				keep.push_back({a.substr(0, dot), a.substr(dot + 1)});
				continue;
			}
			break;
		}
		extra_args(args, argidx, design);
		log_header(design, "Executing CHIP_FSM pass (codes of state registers).\n");
		std::ofstream rf;
		if (!report.empty()) { rf.open(report); rf << "module\tregister\tbits\tafter_reset\tcodes\n"; }
		std::vector<int> found(keep.size());
		std::vector<std::string> bad;
		int kept = 0, recoded = 0;
		for (auto module : design->modules()) {
			if (module->get_blackbox_attribute()) continue;
			std::string name = log_id(module), base = name.substr(0, name.find('$'));
			pool<RTLIL::Wire*> stays;
			for (size_t i = 0; i < keep.size(); i++)
				if (base == keep[i].first) {
					RTLIL::Wire *w = module->wire(RTLIL::escape_id(keep[i].second));
					if (!w) log_error("chip_fsm: module %s has no register %s (-keep %s.%s).\n", name.c_str(), keep[i].second.c_str(), base.c_str(), keep[i].second.c_str());
					w->attributes[ID::fsm_encoding] = RTLIL::Const("none");
					stays.insert(w);
					found[i]++;
				}
			for (auto w : module->wires()) {
				bool k = stays.count(w);
				if (!k && (!w->attributes.count(ID::fsm_encoding) || w->attributes.at(ID::fsm_encoding).decode_string() == "none")) continue;
				std::string why;
				RTLIL::Const v = after_reset(module, w, why);
				(k ? kept : recoded)++;
				if (!k && !why.empty()) bad.push_back(name + "." + log_id(w) + ": " + why);
				if (rf.is_open()) rf << name << "\t" << log_id(w) << "\t" << w->width << "\t" << (why.empty() ? v.as_string() : "none") << "\t" << (k ? "kept" : "re-coded") << "\n";
			}
		}
		for (size_t i = 0; i < keep.size(); i++) {
			log("%s.%s: in %d modules\n", keep[i].first.c_str(), keep[i].second.c_str(), found[i]);
			if (all && !found[i]) log_error("chip_fsm: the design has no module %s (-keep %s.%s).\n", keep[i].first.c_str(), keep[i].first.c_str(), keep[i].second.c_str());
		}
		log("%d registers keep the RTL's codes, %d are to be re-coded.\n", kept, recoded);
		if (!bad.empty()) {
			for (auto &b : bad) log("no reset: %s\n", b.c_str());
			log_error("chip_fsm: %d registers to be re-coded have no reset (%s): give them one, or keep their codes (bin/chip_synth.sh --keep-codes; docs/chip-state-codes.md).\n", GetSize(bad), bad[0].c_str());
		}
	}
} ChipFsmPass;

PRIVATE_NAMESPACE_END
