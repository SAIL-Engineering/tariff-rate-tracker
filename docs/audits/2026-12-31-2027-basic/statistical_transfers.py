"""USITC change record (2026 Basic -> 2027 Basic) -> statistical transfers: revision, old, new."""
import re,sys,json,csv
L=open(sys.argv[1]).read().splitlines();root=sys.argv[2];out=sys.argv[3]
ents=[];cur=None
for l in L:
    m=re.match(r'\s{0,3}(\d{4}\.\d\d\.\d{4})\s+(\S.*)',l)
    if m:
        # columns: nature, date, source, edition
        e=re.search(r'\s{2,}((?:January|February|March|April|May|June|July|August|September|October|November|December) \d+, 20\d\d)\s+(.+?)\s{2,}(Rev \d+|2027|Basic)\s*$',m[2])
        nat=m[2][:e.start()] if e else m[2]
        cur=dict(code=m[1].replace('.',''),nat=nat.strip(),date=e and e[1],src=e and e[2].strip(),ed=e and e[3]);ents.append(cur)
    elif re.match(r'\s*\d+\s*$',l) or 'Item Changed' in l or not l.strip(): continue
    elif cur and re.match(r'\s{8,}',l): cur['nat']+=' '+l.strip()
    else: cur=None
bad=[e for e in ents if not e['ed']];print('entries',len(ents),'unparsed columns',len(bad),bad[:5])
pairs=set()
for e in ents:
    if '484(f)' not in (e['src'] or ''): continue
    refs=[x.replace('.','') for x in re.findall(r'\d{4}\.\d\d\.\d{4}',e['nat'])]
    rev='2027_basic' if e['ed']=='2027' else '2026_rev_'+e['ed'].split()[1] if e['ed'].startswith('Rev') else '2026_basic'
    if 'transferred to' in e['nat']: pairs|={(rev,e['code'],r) for r in refs}
    if 'transferred from' in e['nat']: pairs|={(rev,r,e['code']) for r in refs}
def codes(r): return {(x.get('htsno')or'').replace('.','') for x in json.load(open(f'{root}/data/hts_archives/hts_{r}.json'))}
N=codes('2027_basic');O=codes('2026_rev_24')
ok={p for p in pairs if len(p[1])==10 and len(p[2])==10 and p[1]!=p[2]}
# a pair counts only when the old number is gone from the 2027 schedule
keep=sorted(p for p in ok if p[1] not in N)
print('pairs',len(pairs),'old number gone',len(keep),'distinct old',len({p[1] for p in keep}))
gone={c for c in O-N if len(c)==10 and not c.startswith('99')}
print('gone since Rev 24 without a successor',sorted(gone-{p[1] for p in keep}))
end={p for p in keep if p[2] not in N};print('successor itself gone (chain)',sorted(end)[:12])
w=csv.writer(open(out,'w'),lineterminator='\n');w.writerow(['revision','old_hts10','new_hts10']);w.writerows(keep)
for c in ('8708295160','8413919055','8413919060','8413919096','8479899599','8479909596','7616995190','8536908585','3004909238','8505110030','8505110090'): print(c,[(p[0],p[2]) for p in keep if p[1]==c])
