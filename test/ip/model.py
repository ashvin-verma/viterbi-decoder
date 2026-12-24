"""Reference model of viterbi_core_ip in the logical state domain, unbounded metrics.

Shares no addressing with the RTL: states are plain shift-register values, survivors a (time, state)
array, metrics are never normalised. The two tie rules are the RTL's, written out logically.
usage: model.py <out prefix> <K> <Q | rROWS> <hard|soft> <n symbols> <seed> <mode> [rate code] [tie0]
The traceback reads Q*(K-1) rows, or ROWS of them (r33). tie0: the tie rule of PACK = 2 (acs_bfly TIE0).
Environment: PMW = metric bits of the core (0 or unset: wide enough), which sets the reset value;
SAT = 1: saturate the stored metrics at 2^PMW - 1 as the core does (otherwise the model stays unbounded, and
agreement with a saturating core says that saturation changed no bit); FORCE = 1: every traceback from state 0;
INFILE: take the received symbols (hex, as in the .in files) from there. Mode 'burst' is an adversarial input, 'burst2' the same
with magnitudes of at most 2 (doubt >= 1).
With a rate code (1..4, CCSDS punctured rates) it also writes <prefix>.pin: the symbols as the chip's pins
get them, one or two per bit time, for the depuncturer in front of the core.
"""
import sys, os, numpy as np
CODES={5:(0o23,0o35),7:(0o117,0o155),9:(0o561,0o753)}
def par(x):
    x=np.array(x); r=np.zeros_like(x)
    while x.any(): r^=x&1; x=x>>1
    return r
def encode(bits,K):
    G=CODES[K]; r=0; out=[]
    for b in bits:
        r=((r<<1)|int(b))&((1<<K)-1); out.append([bin(r&g).count('1')&1 for g in G])
    return np.array(out)
def decode(rx,doubt,K,Q,MAG,init,force=None,sat=None,tie0=False,rows=None):
    M=K-1;S=1<<M;ROWS=rows or Q*M
    s=np.arange(S); b=s&1; p0=s>>1; p1=p0|(S>>1)
    G=CODES[K]
    e0=np.stack([par(((p0<<1)|b)&g) for g in G],1)     # branch symbol from p0; from p1 it is the complement
    pm=np.full(S,init,dtype=np.int64); pm[0]=0
    hist=[]; out=[]; lo=[]; prev_min=0; peak=0
    par6=par(s)
    for t in range(len(rx)):
        mag=MAG-doubt[t]
        c0=((e0!=rx[t])*mag).sum(1); c1=((e0==rx[t])*mag).sum(1)
        m0=pm[p0]+c0; m1=pm[p1]+c1
        # tie: the predecessor whose oldest bit equals the new bit
        if tie0:   # acs_bfly TIE0 = 1: the predecessor in bank 0 (even parity) wins
            d=np.where(par6[p0]==0, m1<m0, m1<=m0).astype(np.int8)
        else:
            d=np.where(b==0, m1<m0, m1<=m0).astype(np.int8)
        pm=np.where(d,m1,m0); hist.append(d)
        if sat is not None: pm=np.minimum(pm,prev_min+sat)
        r=t%M
        # address of state: rotate right by r+1 (addresses after symbol t); sweep order n = low bits of bank 0 partner
        a=((s>>((r+1)%M))|(s<<(M-(r+1)%M)))&(S-1)
        f=M-1-r; bank=par6[a]; a0=np.where(bank,a^(1<<f),a); n=a0&(S//2-1)
        mn=pm.min(); peak=max(peak,int((pm-prev_min).max())); prev_min=mn
        c=np.flatnonzero(pm==mn); key=n[c]*2+(1-bank[c]); st=int(c[np.argmax(key)])   # latest n, bank 0 first
        if t>=ROWS+M-1:
            x=0 if (force is not None and force[t]) else st
            for k in range(ROWS): 
                dd=int(hist[t-k][x]); x=(x>>1)|(dd<<(M-1))
            out.append(dd)
    return np.array(out,dtype=np.int8),peak
if __name__=='__main__':
    pre,K,Q,kind,N,seed,mode=sys.argv[1],int(sys.argv[2]),sys.argv[3],sys.argv[4],int(sys.argv[5]),int(sys.argv[6]),sys.argv[7]
    ROWS=int(Q[1:]) if Q[0]=='r' else int(Q)*(K-1)
    rng=np.random.default_rng(seed); MAG=3 if kind=='soft' else 1
    PMW=int(os.environ.get('PMW','0')); SAT=os.environ.get('SAT')=='1'; FORCE=os.environ.get('FORCE')=='1'
    SP={5:5,7:8,9:10}[K]; W=PMW or int(np.ceil(np.log2(SP*MAG+1))); init=1<<(W-1)
    bits=rng.integers(0,2,N); tx=encode(bits,K)
    if mode=='clean': rx=tx.copy(); doubt=np.zeros_like(tx)
    elif mode in ('burst','burst2'):                       # clean at full magnitude, 10 % random symbols, the path jumps now and then
        rx=[]; st=0; G=CODES[K]
        for t in range(N):
            if rng.random()<0.01: st=int(rng.integers(1<<(K-1)))
            r=(st<<1)|int(bits[t]); st=r&((1<<(K-1))-1); rx.append([bin(r&g).count('1')&1 for g in G])
        rx=np.array(rx); doubt=np.zeros_like(rx); z=rng.random(N)<0.1
        rx[z]=rng.integers(0,2,(int(z.sum()),2))
        if kind=='soft': doubt[z]=rng.integers(0,MAG+1,(int(z.sum()),2))
        if mode=='burst2': doubt=np.maximum(doubt,1)        # no magnitude above 2
    elif mode=='random': rx=rng.integers(0,2,tx.shape); doubt=rng.integers(0,MAG+1,tx.shape) if kind=='soft' else np.zeros_like(tx)
    else:
        ebn0=10**(float(mode)/10); sig=np.sqrt(1/(2*0.5*ebn0))
        y=(1-2*tx)+sig*rng.standard_normal(tx.shape); rx=(y<0).astype(int)
        doubt=(3-np.minimum(np.rint(np.abs(y)/0.33),3)).astype(int) if kind=='soft' else np.zeros_like(tx)
    if os.environ.get('INFILE'):
        v=np.array([int(x,16) for x in open(os.environ['INFILE']).read().split()]); N=len(v); bits=np.zeros(N,int)
        rx=np.stack([v>>5&1,v>>4&1],1); doubt=np.stack([v>>2&3,v&3],1) if kind=='soft' else np.zeros((N,2),int)
    rate=int(sys.argv[8]) if len(sys.argv)>8 and sys.argv[8].isdigit() else 0
    pat={0:[3],1:[3,1],2:[3,1,2],3:[3,1,2,1,2],4:[3,1,1,1,2,1,2]}[rate]     # bit 1: C1 sent, bit 0: C2 sent
    mask=np.array([pat[t%len(pat)] for t in range(N)])
    junk=rng.integers(0,16,N)
    with open(pre+'.pin','w') as f:
        for t in range(N):
            r,d,m=rx[t],doubt[t],mask[t]
            if m==3: v=(r[0]<<5)|(r[1]<<4)|(d[0]<<2)|d[1]
            else:
                i=0 if m==2 else 1                       # the one symbol sent goes on the upper pins
                v=(r[i]<<5)|(d[i]<<2)|(junk[t]&0x13)     # the other pins: don't care
            f.write('%x\n'%v)
    doubt=doubt.copy(); doubt[mask==1,0]=MAG; doubt[mask==2,1]=MAG
    out,peak=decode(rx,doubt,K,None,MAG,init,np.ones(N,int) if FORCE else None,(1<<PMW)-1 if (PMW and SAT) else None,tie0='tie0' in sys.argv[8:],rows=ROWS)
    assert PMW or peak<(1<<W),peak
    with open(pre+'.in','w') as f:
        for r,d in zip(rx,doubt): f.write('%x\n'%((r[0]<<5)|(r[1]<<4)|(d[0]<<2)|d[1]))
    open(pre+'.exp','w').write(''.join('%d\n'%b for b in out))
    e=(out!=bits[:len(out)]).mean()
    print(f'K={K} Q={Q} {kind} {mode}: {N} symbols, {len(out)} bits out, BER vs sent {e:.2e}, peak stored metric {peak} of {(1<<W)-1}'+(' (saturated)' if PMW and SAT else ''))
