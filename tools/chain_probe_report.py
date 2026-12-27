"""chain_probe_report.py <col_probe.txt> ...: completion, lag and clocks a superblock from tb/col_probe.sv, and the model on them (K60-257)"""
import sys,os; sys.path.insert(0,os.path.dirname(os.path.abspath(__file__))); import chain_model as m
for fn in sys.argv[1:]:
    for l in open(fn):
        if l[0]=="N": print(l.strip())
    print("late:",[l.split() for l in open(fn) if l[0]=="A"][:5], sum(l[0]=="A" for l in open(fn)))
    for k,f in enumerate(m.parse_probe(fn)):
        n=len(f["b"]); nc,nr=f["nc"],f["nr"]
        print("==",fn.split("/")[-2],k,f["w"],f["h"],"sb",f["sb"],"measured",f["end"],"today replay",round(m.today(f)))
        c=sorted(f["comp"]); print(" completion after next start: min",c[0],"median",c[n//2],"p99",c[int(n*.99)],"max",c[-1],"late",sum(x>0 for x in c))
        for p in (0,1,2):
            v=[x for (b,q),x in f["probe"]["L"].items() if q==p]; print("  plane",p,"max lag, 4x4 cols: max",max(v),"typ",sorted(v)[len(v)//2],end=";")
        print()
        l=sorted(f["lag"]); print(" lag clocks median",l[n//2],"p99",l[int(n*.99)],"max",l[-1],"| chain clocks a sb: min %d median %d max %d"%(min(f["b"]),sorted(f["b"])[n//2],max(f["b"])))
        r=[max(f["b"][i*nc:(i+1)*nc])/(sum(f["b"][i*nc:(i+1)*nc])/nc) for i in range(nr)]; print(" dearest sb / band mean: worst band %.2f median %.2f"%(max(r),sorted(r)[nr//2]),"band min/max",min(f["band"]),max(f["band"]))
        fl=f["fl"]; print(" flush/band measured", fl and (min(fl),sorted(fl)[nr//2],max(fl)))
        for kw in (dict(),dict(even=True)):
            for D,F,K in ((10,11,512),(8,11,512),(6,11,512)):
                st={}; o=m.today(f); c=m.columns(f,D,F,K,0.9,24400,lastK=256,stat=st,**kw); print("  ",kw,D,F,K,"%+.2f %%"%(100*(c/o-1)),{a:round(b) for a,b in st.items()})
