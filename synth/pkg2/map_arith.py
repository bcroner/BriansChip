"""Area and delay of each wide multiplier and divider found by map.py."""
import json,re,subprocess,os,sys,collections
src=open(os.path.join(os.path.dirname(os.path.abspath(__file__)),'map.py')).read(); exec(src[src.index("Y="):src.index("name,top")])
need=collections.Counter()
for n in('omni','gfx','boner'):
    if os.path.exists(f'out/{n}.json'):
        for r in json.load(open(f'out/{n}.json')).values():
            for k,c in r['big'].items(): need[k]+=c*r['n']
try: got=json.load(open('out/arith.json'))
except Exception: got={}
for k,c in sorted(need.items(),key=lambda x:int(x[0].split()[1])*int(x[0].split()[2])):
    if k in got: continue
    op,a,b,y,s=k.split(); s='signed ' if s=='1' else ''
    f='out/ar_'+k.replace(' ','_'); sym=dict(mul='*',div='/',mod='%')[op]
    open(f+'.v','w').write(f"module top(input {s}[{int(a)-1}:0] a, input {s}[{int(b)-1}:0] b, output {s}[{int(y)-1}:0] y); assign y = a {sym} b; endmodule\n")
    A=ABC if op=='mul' or int(a)<40 else "+strash;&get,-n;&nf;&put;topo;stime,-p"
    s=f'read_verilog {f}.v; hierarchy -top top; proc; opt; {"booth;" if op=="mul" else ""} alumacc; opt; techmap; opt -fast; abc -D 1000 {LIBS} -script "{A}"; opt_clean; tee -o {f}.stat stat {LIBS}'
    try: subprocess.run([Y,'-q','-l',f+'.log','-p',s],capture_output=True,timeout=1200)
    except subprocess.TimeoutExpired: print(k,'timeout'); continue
    try:
        ar=float(re.findall(r"Chip area for .*?: ([\d.]+)",open(f+'.stat').read())[-1]); d=float(re.findall(r"Delay = *([\d.]+) ps",open(f+'.log').read())[-1])
    except Exception as e: print(k,'failed',e); continue
    got[k]=dict(area=ar,delay_ps=d,count=c); json.dump(got,open('out/arith.json','w'),indent=1)
    print(k,f'x{c}',ar,d,flush=True)
