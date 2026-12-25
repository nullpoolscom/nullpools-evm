#!/usr/bin/env python3
"""Builds chains.json from a local checkout of github.com/ethereum-lists/chains (_data/chains).
Usage: python3 build.py /path/to/chains/_data/chains > chains.json
Only public RPC endpoints are used (no API keys). Hand-set values below override the registry."""
import json, re, sys, glob, os

SRC = sys.argv[1]
# slug, chainId, l2, compat ("confirmed" = vendor docs state Cancun/MCOPY; "expected" = same stack as a confirmed
# chain or newer than Cancun, not individually confirmed; "check" = docs say unclear, run preflight first)
LIST = [
 ("robinhood",4663,True,"expected"),("ethereum",1,False,"confirmed"),("hyperevm",999,False,"expected"),("elysium",99901,True,"expected"),
 ("bnb",56,False,"confirmed"),("base",8453,True,"confirmed"),("polygon",137,False,"confirmed"),
 ("arbitrum",42161,True,"expected"),("optimism",10,True,"confirmed"),("linea",59144,True,"confirmed"),("scroll",534352,True,"confirmed"),
 ("mantle",5000,True,"expected"),("mode",34443,True,"confirmed"),("zora",7777777,True,"confirmed"),
 ("taiko",167000,True,"expected"),("manta",169,True,"expected"),("fraxtal",252,True,"confirmed"),("ink",57073,True,"confirmed"),
 ("unichain",130,True,"confirmed"),("worldchain",480,True,"confirmed"),("soneium",1868,True,"confirmed"),
 ("opbnb",204,True,"expected"),("katana",747474,True,"expected"),("avalanche",43114,False,"confirmed"),("gnosis",100,False,"expected"),
 ("celo",42220,True,"confirmed"),("sonic",146,False,"expected"),("cronos",25,False,"confirmed"),("moonbeam",1284,False,"confirmed"),
 ("moonriver",1285,False,"confirmed"),("aurora",1313161554,False,"expected"),("sei",1329,False,"confirmed"),("berachain",80094,False,"expected"),
 ("flare",14,False,"confirmed"),("core",1116,False,"check"),("monad",143,False,"expected"),("arc",5042,False,"expected"),("stable",988,False,"check"),("plasma",9745,False,"expected"),("apechain",33139,True,"confirmed"),("kaia",8217,False,"confirmed"),
]
NAMES = {"bnb":"BNB Chain","polygon":"Polygon","ethereum":"Ethereum","arbitrum":"Arbitrum One","optimism":"Optimism","manta":"Manta Pacific","worldchain":"World Chain",
 "opbnb":"opBNB","katana":"Katana","avalanche":"Avalanche C-Chain","sonic":"Sonic","sei":"Sei","flare":"Flare","core":"Core","celo":"Celo","gnosis":"Gnosis",
 "cronos":"Cronos","aurora":"Aurora","arc":"Arc","stable":"Stable","plasma":"Plasma","monad":"Monad","hyperevm":"HyperEVM","robinhood":"Robinhood Chain","fraxtal":"Fraxtal","kaia":"Kaia"}
# Hand-set where the registry is stale or wrong.
FIXED = {
 "apechain":dict(rpc="https://rpc.apechain.com/http",explorer="https://apescan.io",native=("APE","ApeCoin")),
 "hyperevm":dict(rpc="https://rpc.hyperliquid.xyz/evm",explorer="https://hyperevmscan.io",native=("HYPE","HYPE")),
 "robinhood":dict(rpc="https://rpc.mainnet.chain.robinhood.com",explorer="https://robinhoodchain.blockscout.com"),
 "elysium":dict(rpc="https://rpc.elysium.kinetiq.xyz",explorer=None,native=("HYPE","HYPE")),
 "ethereum":dict(rpc="https://ethereum-rpc.publicnode.com"),
 "bnb":dict(rpc="https://bsc-rpc.publicnode.com"),
 "polygon":dict(rpc="https://polygon-bor-rpc.publicnode.com"),
 "base":dict(rpc="https://base-rpc.publicnode.com"),
 "avalanche":dict(explorer="https://snowscan.xyz"),
 "arc":dict(rpc="https://rpc.mainnet.arc.io",explorer="https://explorer.arc.io",native=("USDC","USDC")),
 "stable":dict(rpc="https://rpc.stable.xyz",explorer="https://stablescan.xyz",native=("USDT0","USDT0")),
 "kaia":dict(rpc="https://public-en.node.kaia.io",explorer="https://kaiascan.io",native=("KAIA","Kaia")),
 "moonbeam":dict(rpc="https://rpc.api.moonbeam.network"),
 "moonriver":dict(rpc="https://rpc.api.moonriver.moonbeam.network"),
}
by = {}
for f in glob.glob(os.path.join(SRC,"eip155-*.json")):
    d = json.load(open(f)); by[d["chainId"]] = d
def pick_rpc(d):
    ok = [r for r in d.get("rpc",[]) if r.startswith("https://") and "${" not in r and not re.search(r"[0-9a-f]{32}", r) and "?" not in r]
    for r in ok:
        if "publicnode.com" in r: return r.rstrip("/")
    return ok[0].rstrip("/") if ok else None
out = []
for slug, cid, l2, compat in LIST:
    d = by.get(cid, {})
    fx = FIXED.get(slug, {})
    nat = fx.get("native") or (d["nativeCurrency"]["symbol"], d["nativeCurrency"]["name"]) if d else fx.get("native")
    nat = fx.get("native") or (d["nativeCurrency"]["symbol"], d["nativeCurrency"]["name"])
    ex = fx["explorer"] if "explorer" in fx else (d["explorers"][0]["url"].rstrip("/") if d.get("explorers") else None)
    name = NAMES.get(slug) or d.get("name", slug).replace(" Mainnet","").strip()
    rpc = fx.get("rpc") or pick_rpc(d)
    assert rpc, slug
    out.append(dict(id=slug, name=name, chainId=cid, native=dict(symbol=nat[0], name=nat[1]), rpc=rpc, explorer=ex, l2=l2, compat=compat))
# Removed: MegaETH (its ecosystem moved away), Lisk (the chain shut down on 2 November 2026) and Blast (shut down earlier).
# Not supported (verified from vendor docs or architecture): Metis (no Cancun), Kava (no PUSH0/Cancun),
# Polygon zkEVM (old EVM, being retired), zkSync Era and Abstract (different bytecode, addresses would differ).
print(json.dumps(out, indent=1))
