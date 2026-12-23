# Worst stored metric (new metric minus previous minimum) at start-up, by breadth-first search over
# reachable metric vectors with all magnitudes at MAG (and erasures), for a given INIT of states != 0.
import sys, numpy as np
K=7; M=K-1; S=1<<M; G=(0o117,0o155); MAG=int(sys.argv[2]) if len(sys.argv)>2 else 3
def par(x):
    x=np.array(x); r=np.zeros_like(x)
    while x.any(): r^=x&1; x=x>>1
    return r
s=np.arange(S); b=s&1; p0=s>>1; p1=p0|(S>>1)
e0=np.stack([par(((p0<<1)|b)&g) for g in G],1)
syms=[]
for r0 in (0,1):
    for r1 in (0,1):
        for m0 in (MAG,0):
            for m1 in (MAG,0):
                if (m0==0 and r0) or (m1==0 and r1): continue
                c0=(e0[:,0]!=r0)*m0+(e0[:,1]!=r1)*m1; c1=(e0[:,0]==r0)*m0+(e0[:,1]==r1)*m1
                syms.append((c0,c1))
def run(init,T=14,cap=150000):
    v=np.full((1,S),init,dtype=np.int16); v[0,0]=0; worst=[]; rng=np.random.default_rng(1)
    for t in range(T):
        nxt=[]
        for c0,c1 in syms:
            n=np.minimum(v[:,p0]+c0, v[:,p1]+c1); nxt.append(n)
        n=np.concatenate(nxt); prev=np.repeat(v.min(1),1)
        stored=(n.reshape(len(syms),-1,S)-v.min(1)[None,:,None]).max()
        worst.append(int(stored))
        n=n-np.tile(v.min(1),len(syms))[:,None]          # store minus previous minimum
        n=np.unique(n,axis=0)
        if len(n)>cap:
            key=n.max(1); idx=np.argsort(-key)[:cap//2]; rest=rng.choice(len(n),cap//2,replace=False)
            n=n[np.unique(np.concatenate([idx,rest]))]
        v=n
    return worst,len(v)
for init in [int(x) for x in sys.argv[1].split(',')]:
    w,n=run(init); print('INIT',init,'MAG',MAG,'worst stored per symbol',w,'vectors kept',n)
