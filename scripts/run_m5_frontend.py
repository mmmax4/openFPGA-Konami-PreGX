#!/usr/bin/env python3
"""Bounded native Quartus front-end/resource gate; no fit or timing qualification."""
from pathlib import Path
import subprocess,json,hashlib,sys,time,shutil
ROOT=Path(__file__).resolve().parents[1]
label=sys.argv[1]
assert label.replace('-','').isalnum() and label.islower()
assert ROOT.name in {'m5-martial01-fit','m5-linescroll01-fit','m5-residual01-fit','m5-yepoch01-fit','m5-alpha-crop01-fit','m5-residual02-fit','m5-residual03-fit','m5-residual04-fit'},'Never compileROOTM1b'
# Isolated bounded frontend: measured qualified DB198MB; newcandidate allocatedDB/reports budget below; keep400MiB reserve.
assert shutil.disk_usage(ROOT).free>=400*1024**2
assert len(sys.argv)==2 or (len(sys.argv)==3 and sys.argv[2]=='--full-map')
mode='map' if len(sys.argv)==3 else ('elab' if ROOT.name in {'m5-linescroll01-fit','m5-residual01-fit','m5-yepoch01-fit','m5-alpha-crop01-fit','m5-residual02-fit','m5-residual03-fit','m5-residual04-fit'} else 'map')
out=ROOT/'build/verification/m5-frontend'/label;out.mkdir(parents=True,exist_ok=False)
start=time.monotonic()
with(out/(mode+'.log')).open('wb')as log:
 try:rc=subprocess.run(['bash','scripts/build.sh',mode],cwd=ROOT,stdout=log,stderr=subprocess.STDOUT,timeout=1800).returncode
 except subprocess.TimeoutExpired:rc=124
(out/'exit').write_text(str(rc)+'\n')
m=ROOT/('build/verification/quartus-'+mode+'-inputs.json')
j={'scope':__doc__,'reviewer':'lead','native_exit':rc,'mode':mode,'resource_fit_qualified':False,'child_reaped':True,'elapsed_s':time.monotonic()-start,'map_manifest':str(m),'map_manifest_sha256':hashlib.sha256(m.read_bytes()).hexdigest()if m.exists()else None,'passed':rc==0,'fit_qualified':False}
(out/'manifest.json').write_text(json.dumps(j,indent=2)+'\n');print(json.dumps(j));raise SystemExit(rc)
