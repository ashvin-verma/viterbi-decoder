"""Reference model of viterbi_core_ip in the logical state domain, unbounded metrics.

Shares no addressing with the RTL: states are plain shift-register values, survivors a (time, state)
array, metrics are never normalised. The two tie rules are the RTL's, written out logically.
usage: model.py <out prefix> <K> <Q | rROWS> <hard|soft> <n symbols> <seed> <mode> [rate code] [tie0]
The traceback reads Q*(K-1) rows, or ROWS of them (r33). tie0: the tie rule of PACK = 2 (acs_bfly TIE0).
With a rate code (1..4, CCSDS punctured rates) it also writes <prefix>.pin: the symbols as the chip's pins
get them, one or two per bit time, for the depuncturer in front of the core.
"""
import sys, numpy as np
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
def decode(rx,doubt,K,Q,MAG,init,force=None,tie0=False,rows=None):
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
    SP={5:5,7:8,9:10}[K]; W=int(np.ceil(np.log2((SP+1)*MAG+1))); init=1<<(W-1)
    bits=rng.integers(0,2,N); tx=encode(bits,K)
    if mode=='clean': rx=tx.copy(); doubt=np.zeros_like(tx)
    elif mode=='random': rx=rng.integers(0,2,tx.shape); doubt=rng.integers(0,MAG+1,tx.shape) if kind=='soft' else np.zeros_like(tx)
    else:
        ebn0=10**(float(mode)/10); sig=np.sqrt(1/(2*0.5*ebn0))
        y=(1-2*tx)+sig*rng.standard_normal(tx.shape); rx=(y<0).astype(int)
        doubt=(3-np.minimum(np.rint(np.abs(y)/0.33),3)).astype(int) if kind=='soft' else np.zeros_like(tx)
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
    out,peak=decode(rx,doubt,K,None,MAG,init,tie0='tie0' in sys.argv[8:],rows=ROWS)
    assert peak<(1<<W),peak
    with open(pre+'.in','w') as f:
        for r,d in zip(rx,doubt): f.write('%x\n'%((r[0]<<5)|(r[1]<<4)|(d[0]<<2)|d[1]))
    open(pre+'.exp','w').write(''.join('%d\n'%b for b in out))
    e=(out!=bits[:len(out)]).mean()
    print(f'K={K} Q={Q} {kind} {mode}: {N} symbols, {len(out)} bits out, BER vs sent {e:.2e}, peak stored metric {peak} of {(1<<W)-1}')
