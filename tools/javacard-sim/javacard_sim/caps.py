#!/usr/bin/env python3
"""javacard_sim.caps: the CAP files a scenario may install, pinned by sha256 and cached locally.

Release CAP files of the applets under test, by digest. A CAP is fetched once into the local
cache ($JAVACARD_SIM_CACHE, default ~/.cache/javacard-sim/caps) and verified at every use; a
file that differs from its pin is refused, never installed. The AIDs (package and applets) are
read from the CAP itself (Header.cap and APPLET-INF/applet.xml), not typed in here.

  ensure("satochip-v0.16-0.2")   -> Path in the cache (download + verify on first use)
  parse_cap(path)                -> (package AID, [(applet AID, class name)])
  plan("satochip-v0.16-0.2")     -> the registry entry

`ntag424-c75e320` has no release: it is the Amperstrand build of Amperstrand/ntag424-applet at
c75e320 ("Source released", GPL-3.0) on ai-legion, pinned by digest; a host without it lists it
as missing and the runner skips it with that reason.
"""
import hashlib
import os
import re
import urllib.request
import xml.etree.ElementTree as ET
import zipfile
from pathlib import Path

SATOCHIP = "https://github.com/Toporin/SatochipApplet/releases/download"
SEEDKEEPER = "https://github.com/Toporin/Seedkeeper-Applet/releases/download"
SMARTPGP = "https://github.com/ANSSI-FR/SmartPGP/releases/download"

CAPS = {
    "satochip-v0.12": dict(family="satochip", version="0.12", url="%s/v0.12/SatoChip-0.12-05.cap" % SATOCHIP,
                           sha256="b608d1a1a53956d58e53e1aceb417a10d3492fa744528a08904eb0b068e293ce"),
    "satochip-v0.14-0.1": dict(family="satochip", version="0.14-0.1", url="%s/v0.14-0.1/SatoChip-0.14-0.1.cap" % SATOCHIP,
                               sha256="26d2b46da9dd55681ab05e1f1818b1a2a57a99ffd15d69999e10bd1e15b865c6"),
    "satochip-v0.14-0.2": dict(family="satochip", version="0.14-0.2", url="%s/v0.14-0.2/SatoChip-v0.14-0.2.cap" % SATOCHIP,
                               sha256="51c1934877d88316948338b0beec8d96500509bed19594ef7a439578b1df5917"),
    "satochip-v0.15-0.1": dict(family="satochip", version="0.15-0.1", url="%s/v0.15-0.1/SatoChip-v0.15-0.1.cap" % SATOCHIP,
                               sha256="83b117ebe047acdb1a171196c709016329ae0d221f9c4d0c606076a634ecdc2a"),
    "satochip-v0.16-0.1": dict(family="satochip", version="0.16-0.1", url="%s/v0.16-0.1/satochip-v0.16-0.1.cap" % SATOCHIP,
                               sha256="602bd6a4ed02346ef4469b426431cb9e9dd4b7fe9dfee12be9603d6db63f179a"),
    "satochip-v0.16-0.2": dict(family="satochip", version="0.16-0.2", url="%s/v0.16-0.2/satochip-v0.16-0.2.cap" % SATOCHIP,
                               sha256="4a3d2ef537eebed8aaadc31c2fdaeef9fd42db0e08b65c4355940d0dba715a40"),
    "seedkeeper-v0.1": dict(family="seedkeeper", version="0.1", url="%s/v0.1/SeedKeeper-0.1-0.1.cap" % SEEDKEEPER,
                            sha256="341d043fe7e30c167883ddb567e15f51baec59947343730681468a4835b727ac"),
    "seedkeeper-v0.2-0.1": dict(family="seedkeeper", version="0.2-0.1", url="%s/v0.2-0.1/SeedKeeper-v0.2-0.1.cap" % SEEDKEEPER,
                                sha256="28dbae3c7c130a6f7d0e6d05f41386ffd93976fd290eaa5d8db708b9903dabcd"),
    "smartpgp-v1.23.2.0": dict(family="smartpgp", version="1.23.2.0 (javacard 3.0.4, rsa up to 4096)",
                                url="%s/v1.23.2.0-javacard-3.1/SmartPGPApplet-v1.23.2.0-javacard-3.0.4-rsa_up_to_4096.cap" % SMARTPGP,
                                sha256="a8b792b9849212a78bd88b223581e51d833a351903268f7a8b50adfbd9023c2a"),
    "ntag424-c75e320": dict(family="ntag424", version="c75e320 (Amperstrand/ntag424-applet, local build on ai-legion)", url=None,
                            local="/root/src/ntag424-applet/build/javacard/ntag424-applet.cap",
                            sha256="1de70ba2cf394d41564c917ef89ab0e8a14bef10a08fbca28aabf24011c21ec5"),
}

SATOCHIP_AID = "5361746F4368697000"
SEEDKEEPER_AID = "536565644B656570657200"


class CapError(RuntimeError):
    """A CAP is missing, unreadable or not the pinned bytes."""


def cache_dir():
    d = Path(os.environ.get("JAVACARD_SIM_CACHE") or Path.home() / ".cache" / "javacard-sim" / "caps")
    d.mkdir(parents=True, exist_ok=True)
    return d


def sha256_file(path, _chunk=1 << 20):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            b = f.read(_chunk)
            if not b:
                break
            h.update(b)
    return h.hexdigest()


def parse_cap(path):
    """(package AID, [(applet AID, class name)]) read from the CAP: Header.cap and APPLET-INF/applet.xml."""
    z = zipfile.ZipFile(path)
    names = z.namelist()
    hdr = [n for n in names if n.endswith("/Header.cap")]
    if not hdr:
        raise CapError("%s: no Header.cap" % path)
    h = z.read(hdr[0])
    names_ = z.namelist()
    applets = []
    xmls = [n for n in names_ if n.endswith("APPLET-INF/applet.xml")]
    if xmls:
        ns = {"jc": "http://java.sun.com/xml/ns/javacard"}
        root = ET.fromstring(z.read(xmls[0]))
        for a in root.findall("jc:applet", ns):
            aid = (a.findtext("jc:applet-AID", default="", namespaces=ns) or "").replace("//aid/", "").replace("/", "")
            applets.append((aid.upper(), a.findtext("jc:applet-class", default="", namespaces=ns)))
    bins = [n for n in names_ if n.endswith("APPLET-INF/applet.cap")]
    if not applets and bins:  # Java Card 2.x CAP: Applet component, tag 03
        b = z.read(bins[0])
        i, count = 5, b[4]
        for _ in range(count):
            n = b[i]
            aid = b[i + 1:i + 1 + n].hex().upper()
            i += 1 + n + 3  # aid, install method offset (2), privileges (1)
            applets.append((aid, ""))
    # Header.cap (Java Card VM spec 6.3): tag(1) size(2) magic(4), version fields, flags, and the
    # package AID as its last field, preceded by its length. The converters of the CAPs here differ
    # in the fields between the magic and the AID, so the AID is located through the RID (the first
    # 5 bytes) of the applets, not through a fixed offset.
    assert h[3:7] == bytes.fromhex("decaffed"), "%s: not a CAP header" % path
    package = None
    rid = bytes.fromhex(applets[0][0][:10]) if applets else None
    for i in range(12, len(h) - 4):
        if h[i] >= 5 and h[i + 1:i + 6] == rid and i + 1 + h[i] == len(h):
            package = h[i + 1:].hex().upper()
            break
    if package is None and len(h) == 13 + h[12]:
        package = h[13:].hex().upper()
    if package is None:
        raise CapError("%s: package AID not found in Header.cap: %s" % (path, h.hex()))
    return package, applets


def ensure(key, cache=None):
    """The pinned CAP in the cache: downloaded on first use, verified at every use. None if a
    local-only CAP is not on this host (the caller records that as the reason for a skip)."""
    e = CAPS[key]
    if e.get("local"):
        p = Path(e["local"])
        if not p.is_file():
            return None
        if sha256_file(p) != e["sha256"]:
            raise CapError("%s: %s is not the pinned build" % (key, p))
        return p
    d = Path(cache) if cache else cache_dir()
    d.mkdir(parents=True, exist_ok=True)
    p = d / (key + ".cap")
    if not p.is_file():
        tmp = p.with_suffix(".part")
        try:
            with urllib.request.urlopen(e["url"], timeout=60) as r, open(tmp, "wb") as f:
                f.write(r.read())
        except Exception as ex:  # noqa: BLE001
            tmp.unlink(missing_ok=True)
            raise CapError("%s: download failed: %r" % (key, ex))
        tmp.rename(p)
    got = sha256_file(p)
    if got != e["sha256"]:
        p.unlink()
        raise CapError("%s: sha256 %s is not the pin %s (file removed)" % (key, got[:16], e["sha256"][:16]))
    return p


def applet_aid_of(key, label_hint=None):
    """The AID of the applet of a CAP to talk to (first applet, or the one whose class matches)."""
    package, applets = parse_cap(ensure(key))
    for aid, cls in applets:
        if label_hint and label_hint.lower() in cls.lower():
            return aid
    return applets[0][0]


def entry(key):
    return dict(CAPS[key], key=key)
