#!/usr/bin/env python3
"""Compiles CE's UAInspector database (priv/ua_inspector, Matomo device-detector YAML)
into pl-ingest/data/ua_db.txt.gz, the form pl_ingest::ua loads: one record per line,
tab-separated fields, a lone \x01 for a missing value (so the server can slice the text
without copying a string per pattern).

Usage: gen_ua_db.py <dir with the ua_inspector .yml files> <out.txt.gz>
CE v3.2.2 ships release 6.3.2: `git show v3.2.2:priv/ua_inspector/<file>`.
Field order and value conversion follow UAInspector.Database.* and Util.YAML.maybe_to_string.
"""
import gzip, sys, yaml

src, out = sys.argv[1], sys.argv[2]
load = lambda f: yaml.safe_load(open(f"{src}/{f}", encoding="utf-8"))


def s(v):
    """Util.YAML.maybe_to_string: nil stays nil, numbers become strings."""
    if v is None:
        return None
    if isinstance(v, bool):
        return "true" if v else "false"
    return str(v)


db = {}
db["release"] = open(f"{src}/ua_inspector.release").read().strip()
db["bots"] = [e["regex"] for e in load("bot.bots.yml")]
clients = []
for typ, f in [("feed reader", "feed_readers"), ("mobile app", "mobile_apps"),
               ("mediaplayer", "mediaplayers"), ("pim", "pim"), ("browser", "browsers"),
               ("library", "libraries")]:
    for e in load(f"client.{f}.yml"):
        clients.append([typ, e["regex"], s(e.get("name")), s(e.get("version"))])
db["clients"] = clients
db["oss"] = [[e["regex"], s(e.get("name")), s(e.get("version")),
              [[v["regex"], s(v.get("version"))] for v in (e.get("versions") or [])]]
             for e in load("os.oss.yml")]


def devices(files):
    out = []
    for f in files:
        for brand, e in load(f).items():
            if "models" in e:
                models = [[m["regex"], s(m.get("brand")), s(m.get("device")), s(m.get("model"))]
                          for m in e["models"]]
            else:
                models = [[e["regex"], None, e.get("device"), s(e.get("model"))]]
            out.append([s(brand), e["regex"], s(e.get("device")), models])
    return out


db["devices"] = devices(["device.consoles.yml", "device.car_browsers.yml", "device.cameras.yml",
                         "device.portable_media_player.yml", "device.mobiles.yml"])
db["hbbtv"] = devices(["device.televisions.yml"])
db["shelltv"] = devices(["device.shell_tv.yml"])
db["notebooks"] = devices(["device.notebooks.yml"])
db["vendor_fragments"] = [[s(b), r] for b, rs in load("vendor_fragment.vendorfragments.yml").items()
                          for r in rs]
pairs = lambda f: [list(next(iter(e.items()))) for e in load(f)]
db["oss_short"] = pairs("short_codes.oss.yml")
db["os_families"] = [[k, [s(c) if c is not None else "" for c in v]] for k, v in pairs("short_codes.os_families.yml")]
db["desktop_families"] = load("short_codes.desktop_families.yml")
db["client_browsers"] = pairs("short_codes.client_browsers.yml")
db["mobile_browsers"] = [s(x) for x in load("short_codes.mobile_browsers.yml")]
NONE = "\x01"
lines = []


def rec(kind, *fields):
    for f in fields:
        assert f is None or ("\t" not in f and "\n" not in f and NONE not in f), f
    lines.append("\t".join([kind] + [NONE if f is None else f for f in fields]))


rec("R", db["release"])
for r in db["bots"]:
    rec("B", r)
for t, r, n, v in db["clients"]:
    rec("C", t, r, n, v)
for r, n, v, versions in db["oss"]:
    rec("O", r, n, v)
    for vr, vv in versions:
        rec("V", vr, vv)
for key, code in [("devices", "D"), ("hbbtv", "H"), ("shelltv", "T"), ("notebooks", "N")]:
    for brand, r, device, models in db[key]:
        rec(code, brand, r, device)
        for mr, mb, md, mm in models:
            rec("M", mr, mb, md, mm)
for b, r in db["vendor_fragments"]:
    rec("F", b, r)
for short, long in db["oss_short"]:
    rec("S", short, long)
for fam, codes in db["os_families"]:
    rec("Y", fam, *codes)
for fam in db["desktop_families"]:
    rec("K", fam)
for short, long in db["client_browsers"]:
    rec("W", short, long)
for short in db["mobile_browsers"]:
    rec("Q", short)
with open(out, "wb") as raw, gzip.GzipFile(fileobj=raw, mode="wb", compresslevel=9, mtime=0) as f:
    f.write(("\n".join(lines) + "\n").encode("utf-8"))
