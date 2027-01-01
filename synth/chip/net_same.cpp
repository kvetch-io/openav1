// net_same: is a flat netlist that OpenROAD wrote (netlist_rd.v, netlist_rt.v, one after the layout) still the one that went in? (K60-293)
//   net_same <top> <before.v> <after.v> <out.tsv> <liberty>...        (through net_same.py, which compiles it)
// The later steps may change sizes, add or remove buffers and tie cells, exchange two inputs where that changes nothing, and copy a gate or a clock gate. Nothing
// else. So no solver is needed: every cell of <before> must be there under its path with the same function, and every input pin, followed back through buffers, assigns
// and ports, must end at the same output of the same cell, the same input of the top or the same constant; so must every output of the top. A cell that was
// not there may be a copy of one that was: the same kind of cell with the same drivers. It is looked up by these, not by its name, its inputs are compared with that
// cell's like all others, and only so may a pin have it as its driver. A copied flip-flop is a difference.
// A net that nothing drives is not a value, never a 0: a pin on it is a difference, also when both netlists have it, and it is named. The one exception: a data bit of a
// memory whose own write enable is a constant 0 in both.
// Said per module of <before>: module, EQUAL or DIFFERENT, cells, pins, why. Returns 0 only if every module is EQUAL.
#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iostream>
#include <map>
#include <set>
#include <sstream>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <vector>
#include <cctype>
using namespace std;
[[noreturn]] void die(const string &s){ cerr<<"net_same: "<<s<<"\n"; exit(2); }
enum { C0=-1, C1=-2, CX=-3, OPEN=-4 };
struct Lib { map<string,map<string,char>> dir; map<string,map<string,string>> fn; set<string> seq,icg; } L;
void liberty(const char *f){
    ifstream i(f); if(!i) die(string("no file ")+f); string l,cell,pin,bus;
    auto arg=[](const string &l){ size_t a=l.find('('),b=l.find(')',a); string s=l.substr(a+1,b-a-1),r; for(char c:s) if(!isspace((unsigned char)c)&&c!='"') r+=c; return r; };
    auto starts=[](const string &l,const char *w){ size_t k=l.find_first_not_of(" \t"); if(k==string::npos) return false; size_t n=strlen(w); if(l.compare(k,n,w)) return false; k+=n; while(k<l.size()&&isspace((unsigned char)l[k])) k++; return k<l.size()&&(l[k]=='('||l[k]==':'); };
    auto val=[](const string &l){ size_t a=l.find(':'); string r; for(size_t k=a+1;k<l.size()&&l[k]!=';';k++) if(l[k]!='"') r+=l[k]; size_t x=r.find_first_not_of(" \t"),y=r.find_last_not_of(" \t\r"); return x==string::npos?string():r.substr(x,y-x+1); };
    while(getline(i,l)){
        if(starts(l,"cell")&&l.find('(')!=string::npos){ cell=arg(l); pin=""; L.dir[cell]; }
        else if((starts(l,"pin")||starts(l,"bus"))&&l.find('(')!=string::npos&&l.find('{')!=string::npos){ pin=arg(l); size_t b=pin.find('['); if(b!=string::npos) pin=pin.substr(0,b); size_t d=l.find("direction"); if(d!=string::npos) L.dir[cell][pin]=val(l.substr(d))[0]; }
        else if(!cell.empty()&&(starts(l,"ff")||starts(l,"latch")||starts(l,"statetable")||starts(l,"ff_bank")||starts(l,"latch_bank"))) L.seq.insert(cell);
        else if(!cell.empty()&&starts(l,"clock_gating_integrated_cell")) L.icg.insert(cell);
        else if(starts(l,"direction")&&!cell.empty()&&!pin.empty()) L.dir[cell][pin]=val(l)[0];
        else if(starts(l,"function")&&!cell.empty()&&!pin.empty()) L.fn[cell][pin]=val(l);
    }
}
struct Pin { int name; vector<int> b; };               // bits, the lowest first; >= 0: a net's bit of the module
struct Cell { int type; string name; vector<Pin> p; };
struct Mod { string name; unordered_map<string,array<int,3>> net; int n=0; vector<pair<string,char>> ports; vector<Cell> cells; vector<pair<int,int>> as; vector<string> nm; vector<int> nb; };
vector<string> S; unordered_map<string,int> SI; int sid(const string &s){ auto x=SI.emplace(s,(int)S.size()); if(x.second) S.push_back(s); return x.first->second; }
struct Text {
    string t; size_t k=0; string tok; bool esc=false;
    Text(const char *f){ FILE *h=fopen(f,"rb"); if(!h) die(string("no file ")+f); fseek(h,0,SEEK_END); t.resize(ftell(h)); rewind(h); if(fread(&t[0],1,t.size(),h)!=t.size()) die("cannot read"); fclose(h); next(); }
    void next(){
        tok.clear(); esc=false; size_t n=t.size();
        while(k<n){ if(isspace((unsigned char)t[k])) k++; else if(t[k]=='/'&&t[k+1]=='/') { while(k<n&&t[k]!='\n') k++; } else if(t[k]=='/'&&t[k+1]=='*'){ k=t.find("*/",k)+2; } else if(t[k]=='('&&t[k+1]=='*'&&t[k+2]!=')'){ k=t.find("*)",k)+2; } else break; }
        if(k>=n) return;
        if(t[k]=='\\'){ size_t a=++k; while(k<n&&!isspace((unsigned char)t[k])) k++; tok=t.substr(a,k-a); esc=true; return; }
        if(isalnum((unsigned char)t[k])||t[k]=='_'||t[k]=='$'){ size_t a=k; while(k<n&&(isalnum((unsigned char)t[k])||t[k]=='_'||t[k]=='$'||t[k]=='\'')) k++; tok=t.substr(a,k-a); return; }
        tok=t[k++];
    }
    bool is(const char *s){ return !esc&&tok==s; }
    void want(const char *s){ if(!is(s)) die(string("expected ")+s+", found "+tok+" at "+to_string(k)); next(); }
};
int netof(Mod &m,const string &n,int lo,int hi){ auto it=m.net.find(n); if(it!=m.net.end()) return it->second[0]; m.net[n]={m.n,lo,hi}; m.nm.push_back(n); m.nb.push_back(m.n); m.n+=hi-lo+1; return m.net[n][0]; }
void expr(Text &x,Mod &m,vector<int> &o){              // appended the lowest first
    if(x.is("{")){ x.next(); vector<vector<int>> v; while(!x.is("}")){ v.emplace_back(); expr(x,m,v.back()); if(x.is(",")) x.next(); } x.next(); for(size_t i=v.size();i--;) o.insert(o.end(),v[i].begin(),v[i].end()); return; }
    if(!x.esc&&isdigit((unsigned char)x.tok[0])){
        size_t q=x.tok.find('\''); if(q==string::npos) die("a number without a width: "+x.tok);
        int w=atoi(x.tok.c_str()); size_t a=q+1; if(tolower(x.tok[a])=='s') a++; char b=tolower(x.tok[a]); string d=x.tok.substr(a+1); vector<int> v; int per=b=='h'?4:b=='b'?1:b=='o'?3:0;
        if(b=='d'){ unsigned long z=strtoul(d.c_str(),0,10); for(int i=0;i<w;i++) v.push_back(i<64&&(z>>i&1)?C1:C0); }
        else for(size_t i=d.size();i--;){ char c=tolower(d[i]); if(c=='_') continue; for(int j=0;j<per;j++) v.push_back(c=='x'||c=='z'?CX:((isdigit((unsigned char)c)?c-'0':c-'a'+10)>>j&1)?C1:C0); }
        v.resize(w,C0); o.insert(o.end(),v.begin(),v.end()); x.next(); return;
    }
    string n=x.tok; x.next(); auto it=m.net.find(n); if(it==m.net.end()){ netof(m,n,0,0); it=m.net.find(n); }
    auto [b,lo,hi]=it->second;
    if(x.is("[")){ x.next(); int a=atoi(x.tok.c_str()),c=a; x.next(); if(x.is(":")){ x.next(); c=atoi(x.tok.c_str()); x.next(); } x.want("]"); if(c<lo||a>hi||a<c) die("bits "+to_string(a)+":"+to_string(c)+" of "+n+" in "+m.name); for(int i=c;i<=a;i++) o.push_back(b+i-lo); }
    else for(int i=lo;i<=hi;i++) o.push_back(b+i-lo);
}
unordered_map<string,Mod> read(const char *f){
    unordered_map<string,Mod> r; Text x(f);
    while(!x.tok.empty()){
        x.want("module"); string n=x.tok; Mod &m=r[n]; m.name=n; x.next(); if(x.is("(")){ while(!x.is(")")) x.next(); x.next(); } x.want(";");
        while(!x.is("endmodule")){
            if(x.tok.empty()) die("the text ends in module "+n);
            if(x.is("input")||x.is("output")||x.is("wire")||x.is("inout")||x.is("supply0")||x.is("supply1")){
                char d=x.tok[0]; if(x.is("inout")||x.is("supply0")||x.is("supply1")) die("a "+x.tok); x.next(); int hi=0,lo=0; if(x.is("wire")) x.next();
                if(x.is("[")){ x.next(); hi=atoi(x.tok.c_str()); x.next(); x.want(":"); lo=atoi(x.tok.c_str()); x.next(); x.want("]"); if(hi<lo) swap(hi,lo); }
                while(true){ netof(m,x.tok,lo,hi); if(d!='w') m.ports.push_back({x.tok,d}); x.next(); if(x.is(",")) { x.next(); continue; } break; } x.want(";");
            } else if(x.is("assign")){
                x.next(); vector<int> a,b; expr(x,m,a); x.want("="); expr(x,m,b); x.want(";"); if(a.size()!=b.size()) die("an assign of two widths in "+n); for(size_t i=0;i<a.size();i++) m.as.push_back({a[i],b[i]});
            } else {
                Cell c; c.type=sid(x.tok); x.next(); c.name=x.tok; x.next(); x.want("(");
                while(!x.is(")")){ x.want("."); Pin p; p.name=sid(x.tok); x.next(); x.want("("); if(!x.is(")")) expr(x,m,p.b); x.want(")"); if(x.is(",")) x.next(); c.p.push_back(move(p)); }
                x.next(); x.want(";"); m.cells.push_back(move(c));
            }
        }
        x.next();
    }
    return r;
}
// a flat view: every net bit of every instance has a number, and what drives it: another bit, a constant, or a cell's output
struct Leaf { const Cell *c; long base; int mod; string path; };
struct Flat {
    vector<long> src;                                   // >= 0: driven by that bit; C0, C1, CX; OPEN: nothing; <= -10: output pin -10-x of `outs`
    struct Out { int leaf; int pin; int bit; }; vector<Out> outs; vector<Leaf> leaf; unordered_map<string,int> at; vector<string> two; vector<pair<string,long>> in,out;
    vector<pair<long,string>> inst;                     // first bit of an instance, its path (for names)
    vector<const Mod*> imod; unordered_map<long,string> tin;
};
char dirof(int type,int pin){ auto c=L.dir.find(S[type]); if(c==L.dir.end()) die("no cell "+S[type]+" in the liberty files"); auto p=c->second.find(S[pin]); if(p==c->second.end()) die("no pin "+S[pin]+" of "+S[type]); return p->second; }
string netname(const Flat &F,long g){
    size_t a=upper_bound(F.inst.begin(),F.inst.end(),make_pair(g,string("\xff")))-F.inst.begin()-1; const Mod *m=F.imod[a]; int k=g-F.inst[a].first; size_t j=upper_bound(m->nb.begin(),m->nb.end(),k)-m->nb.begin()-1; auto &z=m->net.at(m->nm[j]);
    return F.inst[a].second+m->nm[j]+(z[2]>z[1]||z[1]?"["+to_string(k-z[0]+z[1])+"]":"");
}
void drive(Flat &F,long g,long v){ if(F.src[g]!=OPEN&&F.src[g]!=v&&F.two.size()<1000) F.two.push_back(netname(F,g)); F.src[g]=v; }
vector<string> MN; unordered_map<string,int> MI;
void build(Flat &F,const unordered_map<string,Mod> &M,const Mod &m,const string &path,long base){
    auto x=MI.emplace(m.name,(int)MN.size()); if(x.second) MN.push_back(m.name); int mi=x.first->second;
    F.inst.push_back({base,path}); F.imod.push_back(&m);
    for(auto [a,b]:m.as){ if(a<0) die("an assign to a constant in "+m.name); drive(F,base+a,b<0?b:base+b); }
    vector<pair<const Cell*,const Mod*>> sub;
    for(auto &c:m.cells){
        auto s=M.find(S[c.type]); if(s!=M.end()){ sub.push_back({&c,&s->second}); continue; }
        int li=F.leaf.size(); F.leaf.push_back({&c,base,mi,path+c.name}); if(!F.at.emplace(F.leaf.back().path,li).second) die("two cells "+path+c.name);
        for(auto &p:c.p) if(dirof(c.type,p.name)=='o') for(size_t i=0;i<p.b.size();i++) if(p.b[i]>=0){ F.outs.push_back({li,p.name,(int)i}); drive(F,base+p.b[i],-9-(long)F.outs.size()); }
    }
    for(auto [c,s]:sub){
        long b=F.src.size(); F.src.resize(b+s->n,OPEN); map<int,const Pin*> pin; for(auto &p:c->p) pin[p.name]=&p; build(F,M,*s,path+c->name+"/",b);
        for(auto &[n,d]:s->ports){
            auto z=s->net.at(n); auto p=pin.find(sid(n)); if(p==pin.end()||p->second->b.empty()) continue; auto &v=p->second->b; if((int)v.size()!=z[2]-z[1]+1) die("port "+n+" of "+path+c->name+": "+to_string(v.size())+" bits");
            for(size_t i=0;i<v.size();i++) if(d=='i') drive(F,b+z[0]+i,v[i]<0?v[i]:base+v[i]); else if(v[i]>=0) drive(F,base+v[i],b+z[0]+i);
        }
    }
}
void top(Flat &F,const unordered_map<string,Mod> &M,const string &t){
    auto m=M.find(t); if(m==M.end()) die("no module "+t); F.src.assign(m->second.n,OPEN); build(F,M,m->second,"",0);
    for(auto &[n,d]:m->second.ports){ auto z=m->second.net.at(n); for(int i=z[1];i<=z[2];i++){ long g=z[0]+i-z[1]; string s=n+"["+to_string(i)+"]"; if(d=='i'){ F.in.push_back({s,g}); F.tin[g]=s; if(F.src[g]!=OPEN) F.two.push_back(s); } else F.out.push_back({s,g}); } }
}
// what a cell is, from the liberty file: a buffer, a tie cell, or its pins and functions; for one with a state, or a macro, its name without the size as well
struct Kind { char k=0; string s; int in=0; };          // b buffer, 0 and 1 tie cells, t a tie cell with an output for each (sky130's conb), g combinational, c clock gate, s with a state or no function
string unsized(const string &t){
    size_t k=t.rfind("_X"); auto num=[&](size_t a,size_t b){ return a<b&&t.find_first_not_of("0123456789p",a)>=b; };
    if(k!=string::npos&&num(k+2,t.size())) return t.substr(0,k); size_t z=t.find("_ASAP7"); if(z!=string::npos&&(k=t.rfind('x',z))!=string::npos&&num(k+1,z)) return t.substr(0,k)+t.substr(z);
    if((!t.compare(0,8,"sky130_f")||!t.compare(0,7,"sg13g2_")||!t.compare(0,9,"gf180mcu_"))&&(k=t.rfind('_'))!=string::npos&&num(k+1,t.size())) return t.substr(0,k); return t; }
vector<Kind> KD; const Kind &kind(int t){
    if((int)KD.size()<(int)S.size()) KD.resize(S.size()+1000); Kind &k=KD[t]; if(k.k) return k; const string &n=S[t]; auto d=L.dir.find(n); if(d==L.dir.end()) die("no cell "+n+" in the liberty files");
    int in=0,out=0; string a,f; bool all=true; for(auto &[p,c]:d->second) if(c=='o'){ out++; auto z=L.fn[n].find(p); if(z==L.fn[n].end()||z->second.empty()) all=false; else f=z->second; k.s+=p+"="+(z==L.fn[n].end()?"":z->second)+";"; } else { in++; a=p; k.s+=p+","; }
    if(L.icg.count(n)){ k.k='c'; k.s=unsized(n)+" "+k.s; } else if(!all||L.seq.count(n)||!out){ k.k='s'; k.s=unsized(n)+" "+k.s; } else { string g; for(char c:f) if(!isspace((unsigned char)c)&&c!='('&&c!=')') g+=c; k.k=in==0&&out==1&&g=="0"?'0':in==0&&out==1&&g=="1"?'1':in==1&&out==1&&g==a?'b':'g'; if(!in&&out>1){ bool tie=true; for(auto &[p,c]:d->second) if(c=='o'&&L.fn[n][p]!="0"&&L.fn[n][p]!="1") tie=false; if(tie) k.k='t'; } if(k.k=='b') k.in=sid(a); }
    return KD[t]; }
// what drives bit v (of a cell in F with base b): one number for "the same thing" in both netlists
struct Src { char k; int leaf; int pin; int bit; long g; };     // k: c cell, i input of the top, 0, 1, x, - nothing
Src follow(const Flat &F,long g){
    for(int n=0;n<1000000;n++){
        long s=g<0?g:F.src[g];
        if(s==C0) return {'0',0,0,0,g}; if(s==C1) return {'1',0,0,0,g}; if(s==CX) return {'x',0,0,0,g};
        if(s==OPEN){ if(F.tin.count(g)) return {'i',0,0,0,g}; return {'-',0,0,0,g}; }
        if(s>=0){ g=s; continue; }
        auto &o=F.outs[-10-s]; auto &l=F.leaf[o.leaf]; auto &t=kind(l.c->type);
        if(t.k=='b'){ const Pin *a=0; for(auto &p:l.c->p) if(p.name==t.in) a=&p; if(!a||a->b.empty()) return {'-',0,0,0,g}; g=a->b[0]<0?a->b[0]:l.base+a->b[0]; continue; }
        if(t.k=='0'||t.k=='1') return {t.k,0,0,0,g}; if(t.k=='t') return {L.fn[S[l.c->type]][S[o.pin]][0],0,0,0,g};
        return {'c',o.leaf,o.pin,o.bit,g};
    }
    return {'-',0,0,0,g};         // a ring of buffers: nothing drives it
}
unordered_map<int,int> COPY;                            // cell of the later netlist -> the one before that it is a copy of
string say(const Flat &F,const Src &s,const Flat *as=0){ switch(s.k){ case 'c': return (as&&COPY.count(s.leaf)?as->leaf[COPY[s.leaf]].path:F.leaf[s.leaf].path)+"."+S[s.pin]+(s.bit?"["+to_string(s.bit)+"]":""); case 'i': return "input "+F.tin.at(s.g); case '-': return "nothing ("+(s.g>=0?netname(F,s.g):string("open"))+")"; default: return string("constant ")+s.k; } }
bool same(const Flat &A,const Src &a,const Flat &B,const Src &b){
    if(a.k!=b.k||a.k=='-'||a.k=='x') return false; if(a.k=='i') return A.tin.at(a.g)==B.tin.at(b.g);
    return a.k!='c'||(a.pin==b.pin&&a.bit==b.bit&&(COPY.count(b.leaf)?COPY[b.leaf]==a.leaf:A.leaf[a.leaf].path==B.leaf[b.leaf].path));
}
// looks up of which cell before a new one is a copy, once with the pins as they are and once with the drivers in any order (the comparison says whether that is allowed)
struct Copies {
    const Flat &A,&B; unordered_map<string,int> in[2]; unordered_map<string,long> ports; unordered_map<int,int> seen; bool made=false;
    Copies(const Flat &a,const Flat &b):A(a),B(b){}
    string key(const Flat &F,const Leaf &l,bool sorted){
        vector<string> v; for(auto &p:l.c->p) if(dirof(l.c->type,p.name)!='o') for(int b:p.b){
            Src s=follow(F,b<0?b:l.base+b); if(s.k=='-'||s.k=='x') return ""; string t(1,s.k); int f=s.leaf;
            if(s.k=='c'){ if(&F==&B){ f=of(s.leaf); if(f<0) return ""; } t+=to_string(f)+"."+to_string(s.pin)+"."+to_string(s.bit); } else if(s.k=='i') t+=F.tin.at(s.g);
            v.push_back(sorted?t:S[p.name]+"="+t); }
        sort(v.begin(),v.end()); string r=kind(l.c->type).s; for(auto &x:v) r+="|"+x; return r;
    }
    int of(int i){          // the cell before that cell i of the later netlist is, or is a copy of; -1: none
        auto f=A.at.find(B.leaf[i].path); if(f!=A.at.end()) return f->second; auto z=seen.emplace(i,-1); if(!z.second) return z.first->second; auto &l=B.leaf[i]; if(!strchr("gc",kind(l.c->type).k)) return -1;
        if(!made){ made=true; for(size_t j=0;j<A.leaf.size();j++) if(strchr("gc",kind(A.leaf[j].c->type).k)) for(int k=0;k<2;k++){ string s=key(A,A.leaf[j],k); if(!s.empty()) in[k].emplace(s,j); } }
        for(int k=0;k<2;k++){ string s=key(B,l,k); auto x=in[k].find(s); if(!s.empty()&&x!=in[k].end()){ seen[i]=x->second; COPY[i]=x->second; return x->second; } }
        return -1;
    }
};
// a liberty function over its pins: ! ' * & + | ^ ( ) and names
struct Fn { const string &f; const map<string,bool> &v; size_t k=0; void sp(){ while(k<f.size()&&isspace((unsigned char)f[k])) k++; }
    bool atom(){ sp(); bool r; if(f[k]=='!'){ k++; return !atom(); } if(f[k]=='('){ k++; r=sum(); sp(); k++; } else { size_t a=k; while(k<f.size()&&(isalnum((unsigned char)f[k])||f[k]=='_')) k++; auto x=v.find(f.substr(a,k-a)); if(x==v.end()) die("function "+f); r=x->second; } sp(); while(k<f.size()&&f[k]=='\''){ r=!r; k++; sp(); } return r; }
    bool prod(){ bool r=atom(); while(sp(),k<f.size()&&(f[k]=='*'||f[k]=='&')){ k++; bool b=atom(); r=r&&b; } return r; }
    bool xr(){ bool r=prod(); while(sp(),k<f.size()&&f[k]=='^'){ k++; bool b=prod(); r=r!=b; } return r; }
    bool sum(){ bool r=xr(); while(sp(),k<f.size()&&(f[k]=='+'||f[k]=='|')){ k++; bool b=xr(); r=r||b; } return r; } };
int main(int n,char **v){
    if(n<6){ cerr<<"net_same <top> <before.v> <after.v> <out.tsv> <liberty>...\n"; return 2; }
    for(int i=5;i<n;i++) liberty(v[i]);
    auto MA=read(v[2]),MB=read(v[3]); 
    Flat A,B; top(A,MA,v[1]); if(A.leaf.empty()) die("no cells in "+string(v[2])); size_t na=MN.size(); top(B,MB,v[1]);
    vector<long> cells(MN.size()),pins(MN.size()); vector<map<string,long>> why(MN.size()); vector<vector<string>> ex(MN.size()); int tm=MI[v[1]]; set<string> dead,unread; long never=0, swapped=0,fill=0,more=0;
    auto bad=[&](int m,const string &k,const string &e){ if(why[m][k]++<4) ex[m].push_back(k+": "+e); };
    Copies copies(A,B); vector<pair<int,int>> todo;
    // the netlist before may have the cell of a copy twice (several clock gates with one enable): same kind, same drivers, so either is right
    auto equal=[&](const Src &a,const Src &c){ if(same(A,a,B,c)) return true; if(a.k!='c'||c.k!='c'||a.pin!=c.pin||a.bit!=c.bit||!COPY.count(c.leaf)) return false; string s=copies.key(A,A.leaf[a.leaf],false); return !s.empty()&&s==copies.key(A,A.leaf[COPY[c.leaf]],false); }; auto trivial=[&](int t){ return strchr("b01t",kind(t).k)!=0; };
    for(size_t i=0;i<B.leaf.size();i++){ auto &r=B.leaf[i]; if(A.at.count(r.path)||trivial(r.c->type)) continue; bool o=false; for(auto &p:r.c->p) o|=dirof(r.c->type,p.name)=='o'; if(!o&&!L.fn.count(S[r.c->type])){ fill++; continue; }        // fill, tap and antenna cells drive nothing
        bool u=false; for(auto &p:r.c->p) u|=!p.b.empty()&&dirof(r.c->type,p.name)=='o'; int a=u?copies.of(i):-1; if(a>=0) todo.push_back({a,(int)i}); else more++; }          // no difference by itself (the clock tree loads a branch with inverters): whatever reads it has another driver than before, and that is one
    for(size_t i=0;i<A.leaf.size();i++){ auto &l=A.leaf[i]; if(trivial(l.c->type)) continue; cells[l.mod]++; auto f=B.at.find(l.path); if(f==B.at.end()) bad(l.mod,"a cell that is gone",l.path+" "+S[l.c->type]); else todo.push_back({(int)i,f->second}); }
    for(auto [li,ri]:todo){ auto &l=A.leaf[li]; auto &r=B.leaf[ri];
        if(kind(l.c->type).k!=kind(r.c->type).k||kind(l.c->type).s!=kind(r.c->type).s){ bad(l.mod,"another cell",r.path+": "+S[l.c->type]+", now "+S[r.c->type]); continue; }
        map<int,const Pin*> q; for(auto &p:r.c->p) q[p.name]=&p; vector<pair<int,pair<Src,Src>>> all; bool differ=false; vector<string> ds;
        for(auto &p:l.c->p){
            if(dirof(l.c->type,p.name)=='o') continue; auto z=q.find(p.name); if(z==q.end()){ bad(l.mod,"a pin that is gone",r.path+"."+S[p.name]); continue; } auto &b=z->second->b; if(b.size()!=p.b.size()){ bad(l.mod,"a pin of another width",l.path+"."+S[p.name]); continue; }
            for(size_t i=0;i<p.b.size();i++){
                pins[l.mod]++; Src a=follow(A,p.b[i]<0?p.b[i]:l.base+p.b[i]),c=follow(B,b[i]<0?b[i]:r.base+b[i]); all.push_back({p.name,{a,c}});
                if(!equal(a,c)){
                    // a data bit of a memory whose own write enable is a constant 0 in both netlists: never written, so what it reads does not matter
                    string pn=S[p.name]; if(pn.size()>2&&pn[0]=='W'&&pn.compare(pn.size()-2,2,"_D")==0){
                        int e=sid(pn.substr(0,pn.size()-1)+"EN"); const Pin *ea=0,*eb=0; for(auto &z:l.c->p) if(z.name==e) ea=&z; for(auto &z:r.c->p) if(z.name==e) eb=&z;
                        if(ea&&eb&&ea->b.size()==p.b.size()&&eb->b.size()==p.b.size()&&follow(A,ea->b[i]<0?ea->b[i]:l.base+ea->b[i]).k=='0'&&follow(B,eb->b[i]<0?eb->b[i]:r.base+eb->b[i]).k=='0'){ never++; if(c.k=='-'&&c.g>=0) unread.insert(netname(B,c.g)); continue; }
                    }
                    string w=r.path+"."+S[p.name]+(p.b.size()>1?"["+to_string(i)+"]":"")+": "+say(A,a)+", now "+say(B,c);
                    if(c.k=='-'){ if(c.g>=0) dead.insert(netname(B,c.g)); bad(l.mod,a.k=='-'||a.k=='x'?"a pin that is open in both netlists":"a pin that nothing drives",w); }
                    else { differ=true; ds.push_back(w); }
                }
            }
        }
        for(auto &p:r.c->p) if(dirof(r.c->type,p.name)!='o'){ bool h=false; for(auto &o:l.c->p) h|=o.name==p.name; if(!h) bad(l.mod,"a pin that was not there",l.path+"."+S[p.name]); }
        if(differ){             // inputs exchanged?
            auto fn=L.fn.find(S[l.c->type]); bool ok=kind(l.c->type).k=='g'&&fn!=L.fn.end()&&!fn->second.empty()&&all.size()<=6; vector<string> key; vector<array<int,2>> id;
            for(auto &[pn,s]:all){ array<int,2> z; int k=0; for(auto *x:{&s.first,&s.second}){ if(x->k=='-'||x->k=='x') ok=false; string t=k?say(B,*x,&A):say(A,*x); size_t j=find(key.begin(),key.end(),t)-key.begin(); if(j==key.size()) key.push_back(t); z[k++]=j; } id.push_back(z); }
            for(auto &p:l.c->p) if(dirof(l.c->type,p.name)=='o'&&ok&&!fn->second.count(S[p.name])) ok=false;
            if(ok) for(auto &[o,f]:fn->second) if(L.dir[S[l.c->type]][o]=='o') for(int x=0;x<1<<key.size()&&ok;x++){ map<string,bool> va,vb; auto bit=[&](int j){ return key[j]=="constant 0"?false:key[j]=="constant 1"?true:bool(x>>j&1); }; for(size_t i=0;i<all.size();i++){ va[S[all[i].first]]=bit(id[i][0]); vb[S[all[i].first]]=bit(id[i][1]); } Fn a{f,va},b{f,vb}; ok=a.sum()==b.sum(); }
            if(ok) swapped++; else for(auto &w:ds) bad(l.mod,"another driver",w);
        }
    }
    unordered_map<string,long> bo; for(auto &[s,g]:B.out) bo[s]=g; set<string> ia,ib; for(auto &x:A.in) ia.insert(x.first); for(auto &x:B.in) ib.insert(x.first); if(ia!=ib) bad(tm,"other inputs of the top","");
    if(B.out.size()!=A.out.size()) bad(tm,"other outputs of the top","");
    for(auto &[s,g]:A.out){ pins[tm]++; auto f=bo.find(s); if(f==bo.end()) continue; Src a=follow(A,g),c=follow(B,f->second); if(!equal(a,c)){ string w="output "+s+": "+say(A,a)+", now "+say(B,c); if(c.k=='-'){ dead.insert(netname(B,c.g)); bad(tm,a.k=='-'||a.k=='x'?"a pin that is open in both netlists":"a pin that nothing drives",w); } else bad(tm,"another driver",w); } }
    for(auto &t:A.two) bad(tm,"two drivers in netlist.v",t); for(auto &t:B.two) bad(tm,"two drivers",t);
    ofstream o(v[4]); long c[2]={0,0};
    for(size_t m=0;m<na;m++){ int k=!why[m].empty(); c[k]++; o<<MN[m]<<"\t"<<(k?"DIFFERENT":"EQUAL")<<"\t"<<cells[m]<<" cells, "<<pins[m]<<" pins\t"; for(auto &x:why[m]) o<<x.second<<" x "<<x.first<<"; "; for(auto &e:ex[m]) o<<e<<" | "; o<<"\n"; }
    for(auto &x:unread) if(!dead.count(x)) cout<<"nothing drives "<<x<<", read only by data pins that are never written\n";
    for(auto &x:dead) cout<<"nothing drives "<<x<<"\n";
    cout<<A.leaf.size()<<" cells before, "<<B.leaf.size()<<" after; "<<COPY.size()<<" copies, "<<fill<<" fill, tap or antenna cells, "<<more<<" others that were not there, "<<swapped<<" with inputs exchanged that may be, "<<never<<" data pins of memories whose write enable is tied to 0 in both, "<<dead.size()<<" nets with a reader and no driver\n";
    for(size_t m=0,k=0;m<na&&k<20;m++) if(!why[m].empty()){ k++; cout<<"DIFFERENT "<<MN[m]<<": "; for(auto &x:why[m]) cout<<x.second<<" x "<<x.first<<"; "; cout<<ex[m][0]<<"\n"; }
    cout<<"net_same: EQUAL "<<c[0]<<", DIFFERENT "<<c[1]<<" of "<<na<<" modules\n"; return c[1]!=0;
}
