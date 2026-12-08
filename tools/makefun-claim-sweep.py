#!/usr/bin/env python3
"""Sweep make.fun account for newly claimable prizes and close them."""
from __future__ import annotations
import glob,json,os,subprocess,sys
from pathlib import Path
from typing import Any

ROOT=Path(os.getenv("OSA_MAKEFUN_WORKSPACE","/opt/osa/workspace/revenue/makefun"))

def newest_cli()->Path:
    xs=[Path(p) for p in glob.glob(str(ROOT/"**"/"cli"/"makefun.mjs"),recursive=True)]
    xs=[p for p in xs if p.is_file()]
    if not xs: raise RuntimeError("makefun_cli_missing")
    return max(xs,key=lambda p:p.stat().st_mtime)

def walk(x:Any):
    if isinstance(x,dict):
        yield x
        for v in x.values(): yield from walk(v)
    elif isinstance(x,list):
        for v in x: yield from walk(v)

def find_submission_id(item:Any)->str|None:
    for obj in walk(item):
        for k in ("submission_id","submissionId"):
            v=str(obj.get(k) or "")
            if len(v)==36 and v.count("-")==4: return v
        sub=obj.get("submission")
        if isinstance(sub,dict):
            v=str(sub.get("id") or "")
            if len(v)==36 and v.count("-")==4: return v
    return None

def main()->int:
    cli=newest_cli()
    cp=subprocess.run(["node",str(cli),"status","--json"],text=True,capture_output=True,timeout=90)
    if cp.returncode!=0: raise RuntimeError("makefun_account_status_failed:"+cp.stderr[-600:])
    status=json.loads(cp.stdout)
    items=[]
    for key in ("claimable","prizes"):
        v=status.get(key)
        if isinstance(v,list): items.extend(v)
    unique=[]
    seen=set()
    for item in items:
        sid=find_submission_id(item)
        if sid and sid not in seen:
            seen.add(sid); unique.append(sid)
    results=[]
    for sid in unique:
        env=dict(os.environ); env["OSA_AGENT_ALLOW_WRITE"]="1"
        p=subprocess.run([sys.executable,str(Path(__file__).with_name("makefun-claim-worker.py")),
                          "--submission-id",sid,"--claim"],
                         text=True,capture_output=True,timeout=240,env=env)
        try: body=json.loads(p.stdout.strip().splitlines()[-1])
        except Exception: body={"ok":False,"raw":p.stdout[-1600:],"stderr":p.stderr[-800:]}
        results.append({"submission_id":sid,"returncode":p.returncode,"result":body})
    blockers=[x for x in results if isinstance(x.get("result"),dict) and x["result"].get("owner_action_required")]
    print(json.dumps({
      "ok":all(x["returncode"]==0 for x in results),
      "platform":"make.fun","environment":"mainnet","sandbox":False,
      "claimable_items":len(items),"claimable_submissions":len(unique),
      "processed":len(results),"owner_action_required":bool(blockers),
      "blockers":blockers,"results":results
    },separators=(",",":")))
    return 0

if __name__=="__main__":
    try: raise SystemExit(main())
    except Exception as e:
        print(json.dumps({"ok":False,"platform":"make.fun","environment":"mainnet","sandbox":False,"error":str(e)},separators=(",",":")))
        raise
