"""Map each distinct module of a die to ASAP7 cells. Multipliers stay in, so a path through one is
measured whole. Wide single-cycle dividers and large memories are taken out first: map_arith.py maps
the dividers, collect.py counts the memories.
Runs in the work folder that run.sh makes."""
import json,re,subprocess,sys,collections,os,time
Y=os.environ.get('YOSYS','oss/oss-cad-suite/bin/yosys')
LIBS=' '.join('-liberty lib/'+f for f in sorted(os.listdir('lib')) if f.endswith('.lib'))
ABC="+strash;&get,-n;&dch,-f;&nf;&put;buffer,-c;topo;upsize,{D};dnsize,{D};stime,-p"
name,top=sys.argv[1:3]; only=sys.argv[3:]
j=json.load(open(name+'.json'))['modules']
cnt=collections.Counter()
def walk(m,k=1):
    cnt[m]+=k
    for x in j[m]['cells'].values():
        if x['type'] in j: walk(x['type'],k)
walk(top)
groups={}
for m in cnt:
    if j[m].get('attributes',{}).get('blackbox'): continue
    sig=(m.split('$')[0],len(j[m]['cells']),sum(int(x['parameters'].get('WIDTH','0'),2) for x in j[m]['cells'].values() if 'ff' in x['type'])+sum(int(x['parameters']['WIDTH'],2)*int(x['parameters']['SIZE'],2) for x in j[m]['cells'].values() if x['type']=='$mem_v2' and int(x['parameters']['SIZE'],2)<100))
    groups.setdefault(sig,[]).append(m)
os.makedirs('out',exist_ok=True)
try: res=json.load(open(f'out/{name}.json'))
except Exception: res={}
for sig,ms in sorted(groups.items(),key=lambda g:g[0][1]):
    m=ms[0]; key=f"{sig[0]}_{sig[1]}_{sig[2]}"; n=sum(cnt[x] for x in ms)
    if only and sig[0] not in only: continue
    if key in res and not only: continue
    t=time.time(); f=f'out/{name}_{key}'
    s=f'''read_rtlil {name}.il
select -list-mod *
select =\\{m}
write_rtlil -selected {f}.il
design -reset
read_rtlil {f}.il
opt_expr -mux_undef; wreduce; peepopt; opt -full; wreduce; opt
select -set bigdiv t:$div t:$mod %u r:A_WIDTH>=24 %i r:B_WIDTH>=5 %i
select -set bigmem t:$mem_v2 r:SIZE>=100 %i
write_json {f}.pre.json
chtype -set BIGDIV @bigdiv
chtype -set BIGMEM @bigmem
memory_map; opt -fast; booth; alumacc; opt -fast; techmap -map +/choices/kogge-stone.v; techmap; opt -fast
dfflegalize -cell $_DFF_P_ x -cell $_DFFSR_PNN_ x -cell $_DLATCH_P_ x
opt -fast
stat
dfflibmap {LIBS}
opt_clean
abc -D 2500 {LIBS} -script "{ABC}"
opt_clean
tee -o {f}.stat stat {LIBS}
'''
    open(f+'.ys','w').write(s)
    # the few blocks ABC cannot optimise in 10 minutes are mapped without optimising, which makes them larger
    for script,limit in ((ABC,600),("+strash;&get,-n;&nf;&put;topo;stime,-p",3000)):
        open(f+'.ys','w').write(s.replace(ABC,script))
        r=subprocess.Popen([Y,'-q','-l',f+'.log','-s',f+'.ys'],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,start_new_session=True)
        try: rc=r.wait(limit); break
        except subprocess.TimeoutExpired: rc=-9; os.killpg(r.pid,9); r.wait()     # ABC is a child of Yosys
    log=open(f+'.log').read()
    st=open(f+'.stat').read() if os.path.exists(f+'.stat') else ''
    a=re.findall(r"Chip area for .*?: ([\d.]+)",st); sq=re.findall(r"of which used for sequential elements: ([\d.]+)",st)
    d=re.findall(r"Delay = *([\d.]+) ps",log)
    pre=json.load(open(f+'.pre.json'))['modules'] if os.path.exists(f+'.pre.json') else {}
    big=collections.Counter(); mems=[]
    for x in (pre.get(m,{}).get('cells') or {}).values():
        p=x['parameters']; g=lambda k:int(p[k],2)
        if x['type'] in('$div','$mod') and g('A_WIDTH')>=24 and g('B_WIDTH')>=5: big[f"{x['type'][1:]} {g('A_WIDTH')} {g('B_WIDTH')} {g('Y_WIDTH')} {g('A_SIGNED')}"]+=1
        if x['type']=='$mem_v2' and g('SIZE')>=100: mems.append([p['MEMID'],g('SIZE'),g('WIDTH'),g('RD_PORTS'),g('WR_PORTS')])
    res[key]=dict(n=n,rc=rc,area=float(a[-1]) if a else None,seq=float(sq[-1]) if sq else 0,delay_ps=float(d[-1]) if d else None,big=dict(big),mems=mems)
    print(key,f"x{n}",res[key]['area'],'um2',res[key]['delay_ps'],'ps',dict(big.most_common(4)),mems,f"rc={rc} {time.time()-t:.0f}s",flush=True)
    if rc: print('   ',[l for l in (log.splitlines()) if 'ERROR' in l][-2:])
    json.dump(res,open(f'out/{name}.json','w'),indent=1)
