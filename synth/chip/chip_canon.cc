// chip_canon: a yosys pass of the chip flow (K60-309). Writes a module as text that depends on its circuit alone: not on the order in which the front end made
// the cells, nor on the names it gave them, nor on what else was read. The rest of the flow starts from this text in a process of its own.
//   chip_canon -dir DIR [-hash]     every module as DIR/m<n>.il, and DIR/modules.tsv: name, name in the text, file, submodules. -hash: cells in the order of their colours only, not of the source lines
// How: every private cell gets a colour from its type, its parameters and what drives its inputs, refined until nothing splits any more (also by what it drives).
// Nets with a public name and the constants are fixed points. Cells are sorted by source position and colour and numbered; wires and memories are numbered as
// the sorted cells use them. Cells that no colour tells apart are the same thing twice; the pass says how many.
#include "kernel/yosys.h"
#include "kernel/sigtools.h"
#include "backends/rtlil/rtlil_backend.h"
#include <fstream>
#include <map>
#include <set>
USING_YOSYS_NAMESPACE
PRIVATE_NAMESPACE_BEGIN
typedef unsigned long long u64;
static u64 mix(u64 h, u64 v) { h ^= v + 0x9e3779b97f4a7c15ULL + (h << 6) + (h >> 2); h *= 0xff51afd7ed558ccdULL; h ^= h >> 32; return h; }
static u64 str(const std::string &s) { u64 h = 1469598103934665603ULL; for (unsigned char c : s) { h ^= c; h *= 1099511628211ULL; } return mix(h, s.size()); }

struct ChipCanonPass : public Pass {
	ChipCanonPass() : Pass("chip_canon", "write a module in an order and with names that hang on its circuit alone") {}
	static bool priv(RTLIL::IdString n) { return n[0] == '$'; }
	static std::string src(RTLIL::AttrObject *c) {
		std::vector<std::string> v; std::string s = c->get_src_attribute(), t;
		for (char ch : s + "|") if (ch == '|') { size_t p = t.rfind('/'); if (p != std::string::npos) t = t.substr(p + 1); std::string k; for (size_t i = 0; i < t.size();) {	// numbers padded: a plain sort is the source's order
				if (!isdigit(t[i])) { k += t[i++]; continue; } size_t j = i; while (j < t.size() && isdigit(t[j])) j++; k += std::string(j - i < 7 ? 7 - (j - i) : 0, '0') + t.substr(i, j - i); i = j; }
				if (!k.empty()) v.push_back(k); t.clear(); } else t += ch;
		std::sort(v.begin(), v.end()); v.erase(std::unique(v.begin(), v.end()), v.end()); std::string r; for (auto &x : v) r += x + "|"; return r;
	}
	void execute(std::vector<std::string> args, RTLIL::Design *design) override {
		std::string dir; int byhash = 0; size_t a;
		for (a = 1; a < args.size(); a++) { if (args[a] == "-dir" && a + 1 < args.size()) { dir = args[++a]; continue; } if (args[a] == "-hash") { byhash = 1; continue; } if (args[a] == "-order" && a + 1 < args.size()) { byhash = atoi(args[++a].c_str()); continue; } break; }
		extra_args(args, a, design);
		log_header(design, "Executing CHIP_CANON pass.\n");
		if (dir.empty()) log_cmd_error("chip_canon: -dir DIR, please.\n");
		std::ofstream list(dir + "/modules.tsv"); int k = 0;
		for (auto m : std::vector<RTLIL::Module*>(design->modules().begin(), design->modules().end()))
			if (!m->get_blackbox_attribute()) { std::string f = "m" + std::to_string(k++) + ".il"; list << m->name.str() << "\t" << base_name(m) << "\t" << f << "\t" << write(design, m, dir + "/" + f, byhash) << "\n"; }
		list.close(); if (!list) log_cmd_error("chip_canon: cannot write in %s\n", dir.c_str());
	}
	static std::string base_name(RTLIL::Module *m) { std::string s = RTLIL::unescape_id(m->name); return s.substr(0, s.find('$')); }
	// returns the submodules' names, in the order of their numbers in the text
	std::string write(RTLIL::Design *design, RTLIL::Module *m, std::string file, int byhash) {
		log_assert(m->processes.empty());
		// ---- the ports, in the order of the source (yosys has numbered them in that of its names)
		auto portorder = [&](RTLIL::Module *t) { std::vector<std::tuple<std::string, std::string, RTLIL::Wire*>> v; for (auto w : t->wires()) if (w->port_id) v.push_back({src(w), w->name.str(), w}); std::sort(v.begin(), v.end(), [](const auto &x, const auto &y) { return std::tie(std::get<0>(x), std::get<1>(x)) < std::tie(std::get<0>(y), std::get<1>(y)); }); std::vector<RTLIL::Wire*> r; for (auto &x : v) r.push_back(std::get<2>(x)); return r; };
		{ int k = 0; for (auto w : portorder(m)) w->port_id = ++k; m->fixup_ports(); }
		// ---- the submodules, numbered in the order of their instances' names
		std::vector<std::pair<std::string, RTLIL::Cell*>> inst; for (auto c : m->cells()) if (auto t = design->module(c->type)) if (!t->get_blackbox_attribute()) inst.push_back({c->name.str(), c});
		std::sort(inst.begin(), inst.end()); std::map<std::string, std::string> kid; std::string kidlist; std::vector<std::pair<std::string, RTLIL::Module*>> kidmod; dict<RTLIL::Cell*, RTLIL::IdString> was;
		for (auto &x : inst) { std::string t = x.second->type.str(); if (!kid.count(t)) { RTLIL::Module *tm = design->module(x.second->type); kid[t] = "\\" + base_name(tm) + "$kid" + std::to_string(kidmod.size()); kidlist += (kidlist.empty() ? "" : " ") + t; kidmod.push_back({kid[t], tm}); } was[x.second] = x.second->type; }
		// ---- the graph
		SigMap sm(m); std::vector<RTLIL::Cell*> cs(m->cells().begin(), m->cells().end()); int n = GetSize(cs);
		dict<RTLIL::SigBit, int> net; std::vector<u64> nc; std::vector<bool> fixed; dict<RTLIL::SigBit, std::string> pub; dict<RTLIL::SigBit, RTLIL::SigBit> prep; dict<RTLIL::SigBit, RTLIL::State> init;
		for (auto w : m->wires()) if (!priv(w->name)) { std::string s = w->name.str(); for (int i = 0; i < w->width; i++) { auto b = sm(RTLIL::SigBit(w, i)); std::string t = (w->port_input ? "0" : "1") + s + "[" + std::to_string(i) + "]"; auto it = pub.find(b); if (it == pub.end() || t < it->second) { pub[b] = t; prep[b] = RTLIL::SigBit(w, i); } } }	// a net with several public names goes by its input port, else by the first name
		for (auto w : m->wires()) if (priv(w->name) && w->attributes.count(ID::init)) { auto v = w->attributes.at(ID::init); for (int i = 0; i < w->width && i < GetSize(v); i++) if (v[i] == RTLIL::S0 || v[i] == RTLIL::S1) init[sm(RTLIL::SigBit(w, i))] = v[i]; }
		auto id = [&](RTLIL::SigBit b) { b = sm(b); auto it = net.find(b); if (it != net.end()) return it->second; int k = GetSize(nc); net[b] = k;
			if (!b.wire) { nc.push_back(mix(77, (int)b.data)); fixed.push_back(true); } else if (pub.count(b)) { nc.push_back(str(pub.at(b))); fixed.push_back(true); } else { nc.push_back(1); fixed.push_back(false); } return k; };
		struct Port { u64 name; bool in, out; std::vector<int> bits; };
		std::vector<std::vector<Port>> ports(n); std::vector<u64> base(n), col(n); std::vector<std::string> sk(n); std::vector<int> mem(n, -1); dict<std::string, int> memid; std::vector<u64> mc;
		for (int i = 0; i < n; i++) {
			RTLIL::Cell *c = cs[i]; c->parameters.sort(RTLIL::sort_by_id_str()); c->attributes.sort(RTLIL::sort_by_id_str()); c->connections_.sort(RTLIL::sort_by_id_str());
			sk[i] = src(c); if (c->attributes.count(ID::src)) c->attributes.erase(ID::src);
			u64 h = str(kid.count(c->type.str()) ? kid.at(c->type.str()) : c->type.str()); if (!priv(c->name)) h = mix(h, str(c->name.str())); h = mix(h, str(sk[i]));
			for (auto &p : c->parameters) { h = mix(h, str(p.first.str())); if (p.first == ID::MEMID && c->type.begins_with("$mem")) { std::string s = p.second.decode_string(); if (s[0] == '$') { if (!memid.count(s)) { memid[s] = GetSize(mc); mc.push_back(5); } mem[i] = memid.at(s); continue; } } h = mix(h, str(p.second.as_string())); }
			base[i] = col[i] = h; RTLIL::Module *t = design->module(c->type);
			for (auto &p : c->connections()) { Port q; q.name = str(p.first.str()); if (t) { auto w = t->wire(p.first); q.in = !w || w->port_input; q.out = !w || w->port_output; } else { q.in = !c->output(p.first); q.out = !c->input(p.first); }
				for (auto b : p.second) q.bits.push_back(id(b)); ports[i].push_back(q); }
		}
		// ---- colours
		int last = -1, rounds = 0; bool back = false;
		while (rounds < 5000) {
			std::vector<u64> nn(nc.size(), 0); rounds++;
			for (int i = 0; i < n; i++) for (auto &p : ports[i]) for (int k = 0; k < GetSize(p.bits); k++) { int b = p.bits[k]; if (fixed[b]) continue; if (p.out || back) nn[b] += mix(mix(mix(col[i], p.name), k), p.out ? 1 : 2); }	// a sum: the order of the users does not count
			for (size_t b = 0; b < nn.size(); b++) if (!fixed[b]) nc[b] = mix(3, nn[b]);
			std::vector<u64> nm(mc.size(), 0); for (int i = 0; i < n; i++) if (mem[i] >= 0) nm[mem[i]] += mix(9, col[i]); mc = nm;
			std::set<u64> s;
			for (int i = 0; i < n; i++) { u64 h = base[i]; for (auto &p : ports[i]) if (p.in || back) { h = mix(h, p.name); for (int b : p.bits) h = mix(h, nc[b]); } if (mem[i] >= 0) h = mix(h, mc[mem[i]]); if (back) h = mix(h, col[i]); col[i] = h; s.insert(h); }
			if (GetSize(s) == n) break;
			if (GetSize(s) <= last) { if (back) break; back = true; last = -1; } else last = GetSize(s);
		}
		// ---- the order
		std::vector<int> o(n); for (int i = 0; i < n; i++) o[i] = i;
		std::vector<int> lev(n, 0), nl(nc.size(), 0);			// how many private steps from a fixed point
		if (byhash >= 2) for (int r = 0; r < 300; r++) { bool ch = false; for (int i = 0; i < n; i++) { int l = 0; for (auto &p : ports[i]) if (p.in) for (int b : p.bits) if (!fixed[b]) l = std::max(l, nl[b]); if (l + 1 > lev[i]) { lev[i] = l + 1; ch = true; for (auto &p : ports[i]) if (p.out) for (int b : p.bits) nl[b] = std::max(nl[b], l + 1); } } if (!ch) break; }
		std::sort(o.begin(), o.end(), [&](int x, int y) {
			if (byhash == 2 && lev[x] != lev[y]) return lev[x] < lev[y];
			if (byhash == 3 && lev[x] != lev[y]) return lev[x] > lev[y];
			if (byhash == 4 && sk[x] != sk[y]) return sk[x] > sk[y];
			if (byhash != 1 && sk[x] != sk[y]) return sk[x] < sk[y]; return col[x] < col[y]; });
		int twins = 0; for (int i = 1; i < n; i++) if (col[o[i]] == col[o[i-1]] && sk[o[i]] == sk[o[i-1]]) twins++;
		// ---- names
		int nw = 0, nm = 0; dict<std::string, std::string> mn; std::vector<RTLIL::Wire*> ws, old, pw;
		for (auto w : m->wires()) (priv(w->name) ? old : pw).push_back(w);
		// Which of a net's private wires is left after opt_clean, and how wide it is, hangs on names: the private wires are made anew, one for each output (then for
		// each input whose bits nobody drives), as wide as the bits it is the first to have
		std::vector<RTLIL::SigBit> bit(nc.size()); std::vector<char> done(nc.size(), 0); std::vector<int> ini(nc.size(), -1);
		for (auto &x : net) if (!x.first.wire || pub.count(x.first)) { bit[x.second] = x.first.wire ? prep.at(x.first) : x.first; done[x.second] = 1; } else if (init.count(x.first)) ini[x.second] = init.at(x.first) == RTLIL::S1;
		for (int pass = 0; pass < 2; pass++) for (int i : o) for (auto &p : ports[i]) if (pass || (p.out && !p.in)) {
			std::vector<int> mine; for (int b : p.bits) if (!done[b]) { done[b] = 1; mine.push_back(b); }
			if (mine.empty()) continue;
			RTLIL::Wire *w = m->addWire(NEW_ID, GetSize(mine)); ws.push_back(w); std::vector<RTLIL::State> v(mine.size(), RTLIL::Sx); bool any = false;
			for (int k = 0; k < GetSize(mine); k++) { bit[mine[k]] = RTLIL::SigBit(w, k); if (ini[mine[k]] >= 0) { v[k] = ini[mine[k]] ? RTLIL::S1 : RTLIL::S0; any = true; } }
			if (any) w->attributes[ID::init] = RTLIL::Const(v); }
		for (int i = 0; i < n; i++) { int k = 0; for (auto &x : cs[i]->connections_) { RTLIL::SigSpec q; for (int b : ports[i][k].bits) q.append(bit[b]); x.second = q; k++; } }
		for (int i : o) { RTLIL::Cell *c = cs[i]; if (mem[i] >= 0) { std::string s = c->getParam(ID::MEMID).decode_string(); if (!mn.count(s)) mn[s] = "$m" + std::to_string(nm++); } }
		std::vector<std::pair<RTLIL::SigBit, RTLIL::SigBit>> con;
		std::sort(pw.begin(), pw.end(), [](RTLIL::Wire *x, RTLIL::Wire *y) { if (x->port_id != y->port_id) return (x->port_id ? x->port_id : 1 << 30) < (y->port_id ? y->port_id : 1 << 30); return x->name.str() < y->name.str(); });
		for (auto w : pw) for (int i = 0; i < w->width; i++) { RTLIL::SigBit b(w, i), r = sm(b); r = r.wire ? prep.at(r) : r; if (r != b) con.push_back({b, r}); }
		for (auto w : old) m->rename(w, NEW_ID);
		for (auto w : ws) { m->rename(w, RTLIL::IdString("$w" + std::to_string(nw++) + "$")); }
		int k = 0; for (int i : o) { if (priv(cs[i]->name)) m->rename(cs[i], RTLIL::IdString("$c" + std::to_string(k++) + "$")); if (mem[i] >= 0) cs[i]->setParam(ID::MEMID, RTLIL::Const(mn.at(cs[i]->getParam(ID::MEMID).decode_string()))); }
		std::map<std::string, RTLIL::Memory*> ml; for (auto &x : m->memories) { std::string s = x.second->name.str(); if (s[0] == '$') { if (!mn.count(s)) continue; s = mn.at(s); } x.second->name = RTLIL::IdString(s); if (s[0] == '$') x.second->attributes.clear(); x.second->attributes.erase(ID::src); x.second->attributes.sort(RTLIL::sort_by_id_str()); ml[s] = x.second; }
		{ decltype(m->memories) all = m->memories, nmem; for (auto &x : all) nmem[x.second->name] = x.second; m->memories = nmem; }
		// ---- the text
		std::ofstream f(file); if (!f) log_cmd_error("chip_canon: cannot write %s\n", file.c_str());
		auto stub = [&](RTLIL::Module *t, std::string n) { f << "attribute \\blackbox 1\nmodule " << n << "\n"; int k = 0; for (auto w : portorder(t)) { auto keep = w->attributes; int id = w->port_id; w->attributes.clear(); w->port_id = ++k; RTLIL_BACKEND::dump_wire(f, "  ", w); w->port_id = id; w->attributes = keep; } f << "end\n"; };
		std::map<std::string, RTLIL::Module*> kids; for (auto c : cs) if (auto t = design->module(c->type)) if (t->get_blackbox_attribute()) kids[t->name.str()] = t;
		for (auto &x : kids) stub(x.second, x.first);
		for (auto &x : kidmod) stub(x.second, x.first);
		m->attributes.clear(); m->attributes.sort(RTLIL::sort_by_id_str());
		for (auto &x : m->attributes) { f << "attribute " << x.first.str() << " "; RTLIL_BACKEND::dump_const(f, x.second); f << "\n"; }
		f << "module \\" << base_name(m) << "\n";
		for (auto w : pw) { w->attributes.erase(ID::src); w->attributes.sort(RTLIL::sort_by_id_str()); RTLIL_BACKEND::dump_wire(f, "  ", w); }
		for (auto w : ws) RTLIL_BACKEND::dump_wire(f, "  ", w);
		for (auto &x : ml) RTLIL_BACKEND::dump_memory(f, "  ", x.second);
		for (int i : o) { RTLIL::IdString t = cs[i]->type; if (was.count(cs[i])) cs[i]->type = RTLIL::IdString(kid.at(t.str())); RTLIL_BACKEND::dump_cell(f, "  ", cs[i]); cs[i]->type = t; }
		for (size_t i = 0; i < con.size(); ) { RTLIL::SigSpec l, r; size_t j = i; for (; j < con.size() && con[j].first.wire == con[i].first.wire; j++) { l.append(con[j].first); r.append(con[j].second); } RTLIL_BACKEND::dump_conn(f, "  ", l, r); i = j; }
		f << "end\n";
		log("%s: %d cells, %d private wires, %d memories; %d rounds%s; %d cells like another one -> %s\n", log_id(m), n, nw, nm, rounds, back ? " (with users)" : "", twins, file.c_str());
		return kidlist;
	}
} ChipCanonPass;
PRIVATE_NAMESPACE_END
