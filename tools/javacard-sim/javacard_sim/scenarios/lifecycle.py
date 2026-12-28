#!/usr/bin/env python3
"""lifecycle: a CAP file installed, selected, deleted and reinstalled through GlobalPlatformPro.

The reference card manager drives the whole GP lifecycle on a factory-fresh card, as PR #347's
run-lifecycle.sh did by hand, here with an assertion on every step and one disposable lane per
CAP version:

  list (fresh) -> INSTALL [for load] + LOAD blocks -> INSTALL [install and make selectable],
  one per applet in the CAP -> GET STATUS -> plain SELECT (FCI) -> GET STATUS of the card
  manager -> DELETE the package with its instances -> gone -> load and install again
  -> recycle the simulator -> gone (a recycled lane is a factory-fresh card).

Params: cap=<key in javacard_sim.caps>
Facts: load_blocks, select_fci, applet_sw_plain (what the applet answers to a plain GET STATUS),
install/sw lists.
"""
from .. import caps
from ..gp import DEFAULT_TEST_KEY, gp, installed, is_apdu, raw, select, sws
from ..scenario import Result, run_main


def install_all(lane, path, package, applets, result, tag=""):
    """Load the CAP and install every applet in it; every step must answer 9000."""
    r = gp(lane, "--load", path)
    loads = [sw.split()[-1] for cmd, sw in r.apdus if sw and (is_apdu((cmd, sw), "E6", "02") or is_apdu((cmd, sw), "E2"))]
    result.check("load%s: rc=0" % tag, r.rc == 0, r.text[-600:] if r.rc else "")
    result.check("load%s: every INSTALL[for load] and LOAD block 9000" % tag, loads and all(s == "9000" for s in loads),
                 " ".join(loads))
    blocks = sum(1 for cmd, _ in r.apdus if is_apdu((cmd, None), "E2"))
    result.fact("load_blocks%s" % tag, blocks)
    for aid, cls in applets:
        r = gp(lane, "-F", "-k", DEFAULT_TEST_KEY, "--create", aid, "--package", package, "--applet", aid)
        inst = [sw.split()[-1] for cmd, sw in r.apdus if sw and is_apdu((cmd, sw), "E6", "0C")]
        result.check("install%s %s (%s): rc=0, 9000" % (tag, aid, cls.rsplit(".", 1)[-1]), r.rc == 0 and inst == ["9000"],
                     "rc=%d sw=%s" % (r.rc, inst))
    return r


def run(lane, params, result: Result):
    key = params["cap"]
    path = caps.ensure(key)
    if path is None:
        return result.skip("%s is not on this host (a local-only build)" % key)
    package, applets = caps.parse_cap(path)
    result.meta.update(cap=key, package=package, applets=[a for a, _ in applets], sha256=caps.sha256_file(path))
    main_aid = applets[0][0]

    r = gp(lane, "-l", "-v")
    result.check("fresh card: list rc=0 and package absent", r.rc == 0 and package not in installed(r), r.text[-400:])
    result.fact("fresh_installed", installed(r))

    install_all(lane, path, package, applets, result)

    r = gp(lane, "-l", "-v")
    have = installed(r)
    result.check("after install: package and applets listed", r.rc == 0 and package in have and all(a in have for a, _ in applets),
                 " ".join(have))
    result.fact("installed", have)

    sel = raw(lane, "00A40400%02X%s00" % (len(main_aid) // 2, main_aid))[0]
    result.check("plain SELECT of %s: 9000" % main_aid, sel[1] == "9000", "FCI=%s SW=%s" % sel)
    result.fact("select_fci", sel[0])
    # the Satochip and SeedKeeper applets: what a plain GET STATUS answers before any secure channel
    if applets[0][1].startswith(("org.satochip", "org.seedkeeper")):
        st = raw(lane, "B03D000000")[0]
        result.fact("get_status_plain", "SW=%s data=%s" % (st[1], st[0][:80]))
        st_ndef = raw(lane, "00A40400%02X%s00" % (len(applets[1][0]) // 2, applets[1][0]))[0] if len(applets) > 1 else None
        if st_ndef:
            result.fact("select_second_applet", "SW=%s FCI=%s" % (st_ndef[1], st_ndef[0]))

    r = gp(lane, "-s", "84F2800000")
    result.check("GET STATUS (card manager, secure): rc=0", r.rc == 0, r.text[-300:])

    r = gp(lane, "--delete", package, "-f")
    result.check("DELETE package with its instances: rc=0, 9000", r.rc == 0 and "9000" in sws(r), "rc=%d sw=%s" % (r.rc, sws(r)))
    r = gp(lane, "-l", "-v")
    result.check("after delete: package gone", r.rc == 0 and package not in installed(r), " ".join(installed(r)))
    result.check("after delete: SELECT 6A82", select(lane, main_aid) == "6A82", select(lane, main_aid))

    install_all(lane, path, package, applets, result, tag=" (reinstall)")
    r = gp(lane, "-l", "-v")
    result.check("reinstall: listed again", r.rc == 0 and package in installed(r), " ".join(installed(r)))

    secs = lane.recycle()
    result.fact("recycle_seconds", secs)
    r = gp(lane, "-l", "-v")
    result.check("recycled lane: factory-fresh, package gone", r.rc == 0 and package not in installed(r), " ".join(installed(r)))
    result.check("recycled lane: SELECT 6A82", select(lane, main_aid) == "6A82")


if __name__ == "__main__":
    raise SystemExit(run_main(run))
