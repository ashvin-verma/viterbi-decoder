# Max path-metric spread of a rate-1/2 code. For received r, M_s - M_best <= cost of rerouting the best path
# into s: over the bits where the two codewords differ, at most `mag` each. Codeword difference = path from
# state 0 to delta in the linear code, any length -> max over delta of the min-weight path 0 -> delta.
import heapq, sys
def par(x): return bin(x).count('1')&1
def W(K,G):
    M=K-1;S=1<<M
    dist={0:0};h=[(0,0)]
    while h:
        d,s=heapq.heappop(h)
        if d>dist[s]: continue
        for b in(0,1):
            r=(s<<1)|b; w=sum(par(r&g) for g in G); n=r&(S-1)
            if d+w<dist.get(n,99): dist[n]=d+w; heapq.heappush(h,(d+w,n))
    return max(dist.values()), dist
for K,G in((3,(0o7,0o5)),(5,(0o23,0o35)),(7,(0o117,0o155)),(9,(0o561,0o753))):
    w,d=W(K,G); print(K,[oct(g) for g in G],'max spread, hard decision =',w,' (old bound RATE*M =',2*(K-1),')')
    for mag in (1,3,7): print('   mag max',mag,': spread <=',w*mag,' stored max (spread + one symbol) <=',w*mag+2*mag)
