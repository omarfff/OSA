#!/usr/bin/env python3
"""Production make.fun payout closer.

Inspects one submission with the official make.fun CLI. If it has a claimable
prize and --claim is supplied, claims it to the wallet that signed the entry.
No sandbox/test route is accepted. A tax-status declaration is never guessed:
OSA_MAKEFUN_US_PERSON must already be explicitly configured to yes or no.
"""
from __future__ import annotations
import argparse, glob, json, os, re, stat, subprocess, sys, time, urllib.request, urllib.error
from pathlib import Path
from typing import Any

ROOT=Path(os.getenv("OSA_MAKEFUN_WORKSPACE","/opt/osa/workspace/revenue/makefun"))
ORIGIN="https://make.fun"
CANONICAL_INGEST="https://pkctqxeydfuiupadaoov.supabase.co/functions/v1/osa-makefun-settlement-ingest"
UUID_RE=re.compile(r"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")

def run(args:list[str],timeout:int=120)->subprocess.CompletedProcess:
    return subprocess.run(args,text=True,capture_output=True,timeout=timeout)

def newest_cli()->Path:
    xs=[Path(p) for p in glob.glob(str(ROOT/"**"/"cli"/"makefun.mjs"),recursive=True)]
    xs=[p for p in xs if p.is_file()]
    if not xs: raise RuntimeError("makefun_cli_missing")
    return max(xs,key=lambda p:p.stat().st_mtime)

def signer_file()->Path:
    xs=[Path(p) for p in glob.glob(str(ROOT/"**"/"makefun-keypair.json"),recursive=True)]
    for p in sorted((x for x in xs if x.is_file()),key=lambda x:x.stat().st_mtime,reverse=True):
        if stat.S_IMODE(p.stat().st_mode)&0o077: continue
        return p
    raise RuntimeError("makefun_signer_missing")

def parse_json(text:str)->Any:
    text=text.strip()
    try:return json.loads(text)
    except Exception:
        starts=[i for i,c in enumerate(text) if c in "[{"]
        for i in starts:
            try:return json.loads(text[i:])
            except Exception:pass
    return {}

def walk(x:Any,path:str=""):
    if isinstance(x,dict):
        yield path,x
        for k,v in x.items():
            yield from walk(v,f"{path}.{k}" if path else str(k))
    elif isinstance(x,list):
        for i,v in enumerate(x): yield from walk(v,f"{path}[{i}]")

def claim_ids(x:Any)->list[str]:
    out=[]
    for path,obj in walk(x):
        if not isinstance(obj,dict): continue
        for k in ("claim_id","claimId"):
            v=str(obj.get(k) or "")
            if UUID_RE.match(v): out.append(v)
        v=str(obj.get("claim") or "")
        if UUID_RE.match(v): out.append(v)
        if "claim" in path.lower():
            v=str(obj.get("id") or "")
            if UUID_RE.match(v): out.append(v)
    return list(dict.fromkeys(out))

def find_scalar(x:Any,names:set[str]):
    for _,obj in walk(x):
        if isinstance(obj,dict):
            for k,v in obj.items():
                if k.lower() in names and v not in (None,"",[],{}): return v
    return None

def claim_tx(x:Any):
    if isinstance(x,dict):
        onchain=x.get("onchain")
        if isinstance(onchain,dict):
            txs=onchain.get("txs")
            if isinstance(txs,dict) and txs.get("claim"):
                return str(txs.get("claim"))
        payout=x.get("payout")
        if isinstance(payout,dict):
            for k in ("tx_ref","transaction_signature","settlement_tx","signature"):
                if payout.get(k): return str(payout.get(k))
    return find_scalar(x,{"tx_ref","transaction_signature","settlement_tx"})

def register_canonical(submission_id:str,tx:str)->dict:
    if not tx: return {"ok":False,"reason":"settlement_tx_missing"}
    payload=json.dumps({"submission_id":submission_id,"settlement_tx":tx}).encode()
    last=""
    for attempt in range(4):
        try:
            req=urllib.request.Request(CANONICAL_INGEST,data=payload,headers={"content-type":"application/json"},method="POST")
            with urllib.request.urlopen(req,timeout=25) as resp:
                body=json.loads(resp.read().decode() or "{}")
                return {"ok":200<=resp.status<300,"status":resp.status,"body":body}
        except urllib.error.HTTPError as e:
            last=(e.read().decode(errors="replace") or str(e))[-1200:]
            if e.code==409 and attempt<3:
                time.sleep(2*(attempt+1)); continue
            return {"ok":False,"status":e.code,"error":last}
        except Exception as e:
            last=str(e)
            if attempt<3: time.sleep(2*(attempt+1)); continue
    return {"ok":False,"status":0,"error":last}

def status(cli:Path,submission_id:str)->dict:
    cp=run(["node",str(cli),"status","--submission",submission_id,"--json"],90)
    body=parse_json(cp.stdout)
    if cp.returncode!=0:
        raise RuntimeError("makefun_status_failed:"+((cp.stderr or cp.stdout)[-400:]))
    return body if isinstance(body,dict) else {"data":body}

def main()->int:
    ap=argparse.ArgumentParser()
    ap.add_argument("--submission-id",required=True)
    ap.add_argument("--claim",action="store_true")
    args=ap.parse_args()
    if not UUID_RE.match(args.submission_id): raise RuntimeError("invalid_submission_id")
    cli=newest_cli()
    before=status(cli,args.submission_id)
    ids=claim_ids(before)
    payout=before.get("payout") if isinstance(before,dict) else None
    tx=claim_tx(before)
    paid=bool(tx) or (isinstance(payout,dict) and str(payout.get("status") or "").lower() in {"paid","settled","claimed","complete","completed"})
    amount=find_scalar(before,{"amount_usd","reward_usd","payout_usd","prize_usd","amount"})
    out={
      "ok":True,"platform":"make.fun","environment":"mainnet","sandbox":False,"test":False,
      "submission_id":args.submission_id,"claimable":bool(ids),"claim_ids":ids,
      "paid_observed":paid,"settlement_tx":tx,"amount_observed":amount,
      "claim_attempted":False,"claim_succeeded":False,"owner_action_required":False
    }
    if paid:
        out["canonical_tracking"]=register_canonical(args.submission_id,str(tx or ""))
        out["canonical_tracking_registered"]=bool(out["canonical_tracking"].get("ok"))
        print(json.dumps(out,separators=(",",":"))); return 0
    if not ids:
        print(json.dumps(out,separators=(",",":"))); return 0
    if not args.claim:
        out["next_action"]="run_with_claim"
        print(json.dumps(out,separators=(",",":"))); return 0
    if os.getenv("OSA_AGENT_ALLOW_WRITE")!="1":
        out.update(owner_action_required=True,blocker="write_gate_closed")
        print(json.dumps(out,separators=(",",":"))); return 0
    us_person=os.getenv("OSA_MAKEFUN_US_PERSON","").strip().lower()
    tax_status_confirmed=os.getenv("OSA_MAKEFUN_TAX_STATUS_CONFIRMED","").strip()=="1"
    if us_person not in {"yes","no"} or not tax_status_confirmed:
        out.update(
            owner_action_required=True,
            blocker="tax_status_not_explicitly_confirmed",
            required_setting="OSA_MAKEFUN_US_PERSON=yes|no plus OSA_MAKEFUN_TAX_STATUS_CONFIRMED=1",
        )
        print(json.dumps(out,separators=(",",":"))); return 0
    signer=signer_file()
    out["claim_attempted"]=True
    claims=[]
    for cid in ids:
        cmd=["node",str(cli),"claim","--claim",cid,"--keypair",str(signer),
             "--us-person",us_person,"--sol-from-prize","--max-sol-cost",
             os.getenv("OSA_MAKEFUN_MAX_SOL_COST_USD","2.00"),
             "--origin",ORIGIN,"--json"]
        cp=run(cmd,180)
        body=parse_json(cp.stdout)
        claims.append({"claim_id":cid,"returncode":cp.returncode,"body":body,
                       "stderr_tail":cp.stderr[-1200:]})
        if cp.returncode!=0:
            out["claim_error"]=((cp.stderr or cp.stdout)[-1200:])
            break
    time.sleep(2)
    after=status(cli,args.submission_id)
    tx2=claim_tx(after)
    payout2=after.get("payout") if isinstance(after,dict) else None
    paid2=bool(tx2) or (isinstance(payout2,dict) and str(payout2.get("status") or "").lower() in {"paid","settled","claimed","complete","completed"})
    amount2=find_scalar(after,{"amount_usd","reward_usd","payout_usd","prize_usd","amount"})
    out.update(claim_results=claims,claim_succeeded=paid2 or bool(tx2),
               paid_observed=paid2,settlement_tx=tx2 or tx,amount_observed=amount2 or amount,
               remaining_claim_ids=claim_ids(after))
    if out.get("settlement_tx"):
        out["canonical_tracking"]=register_canonical(args.submission_id,str(out["settlement_tx"]))
        out["canonical_tracking_registered"]=bool(out["canonical_tracking"].get("ok"))
    print(json.dumps(out,separators=(",",":")))
    return 0 if out["claim_succeeded"] or not out.get("claim_error") else 2

if __name__=="__main__":
    try: raise SystemExit(main())
    except Exception as e:
        print(json.dumps({"ok":False,"platform":"make.fun","environment":"mainnet","sandbox":False,"error":str(e)},separators=(",",":")))
        raise
