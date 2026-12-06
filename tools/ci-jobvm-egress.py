#!/usr/bin/env python3
"""ci-jobvm-egress — the ONLY way out of a job VM.

A job VM runs on QEMU user networking in restricted mode (restrict=on): it can
reach NOTHING — not the host, not the site LAN, not the internet (measured
2026-12-05: even a connection to a public IP address fails). The one exception
is this proxy, wired in with QEMU's guestfwd: the VM sends it HTTP CONNECT
(for https) or absolute-URI HTTP (for http) requests, the proxy checks the
destination against an allowlist and, only then, connects from the host.

So the VM's egress is deny-by-default with a record of every decision, and the
host's own firewall, routes and NAT are not touched at all.

Usage:
  tools/ci-jobvm-egress.py --listen 127.0.0.1:3128 --allow FILE [--log FILE]
                           [--connect-timeout 20]
  tools/ci-jobvm-egress.py --self-test
  tools/ci-jobvm-egress.py --fuzz SECONDS [--seed N] [--min-cases N]

  --allow FILE   one entry per line, `suffix` or `suffix:port`, `#` comments.
                 A destination matches when its host name equals the suffix or
                 ends with `.` + suffix, and the port matches (any of the
                 default ports 80/443 when the entry has none). An entry with
                 a `*` is a glob matched against the whole host name instead
                 (for an account family that must not become a whole domain).
  --log FILE     append one line per decision (default: stderr)
  --self-test    check the allowlist logic and the protocol handling without
                 any network.
  --fuzz SECONDS a seeded randomised test of the request path: at least
                  SECONDS, and at least --min-cases (200000) cases, whichever
                  is longer. In one process, with the origin and the resolver
                  as stubs. One line on stdout; exit 1 on the first case that
                  breaks an invariant, saying which.

Exit codes: 0 ok; 1 failure; 2 usage.
"""
import argparse
import asyncio
import io
import random
import fnmatch
import ipaddress
import re
import socket
import os
import sys
import time

DEFAULT_PORTS = (80, 443)
MAX_HEADER_BYTES = 16384


def load_allowlist(path):
    """Return [(suffix, port-or-None), ...] from the allowlist file."""
    entries = []
    with open(path, encoding="utf-8") as fh:
        for n, line in enumerate(fh, 1):
            text = line.split("#", 1)[0].strip().lower()
            if not text:
                continue
            host, sep, port = text.rpartition(":")
            if sep:
                if not port.isdigit():
                    raise SystemExit(f"ci-jobvm-egress: {path}:{n}: bad port in {text!r}")
                entries.append((host, int(port)))
            else:
                entries.append((text, None))
    if not entries:
        raise SystemExit(f"ci-jobvm-egress: {path}: no allowlist entries")
    return entries


def host_matches(host, suffix):
    """`host` equals `suffix`, is a subdomain of it, or matches it as a glob."""
    if "*" in suffix:
        return fnmatch.fnmatchcase(host, suffix)
    return host == suffix or host.endswith("." + suffix)


def allowed(host, port, entries):
    """True when (host, port) matches an allowlist entry."""
    host = (host or "").lower().strip("[]")
    for suffix, eport in entries:
        if not host_matches(host, suffix):
            continue
        if eport is None:
            if port in DEFAULT_PORTS:
                return True
        elif port == eport:
            return True
    return False


LINE_END = re.compile(rb"\r\n|\n|\r")
CONTROL = re.compile(r"[\x00-\x1f\x7f]")
TOKEN = re.compile(r"[!#$%&'*+\-.^_`|~0-9A-Za-z]+")


def parse_target(line):
    """Parse a request line.

    Returns (kind, host, port, rest) with kind in {"connect", "absolute"} for a
    request the proxy can serve, or (None, reason, None, None).

    Exactly what a request line is: three fields separated by one space each,
    a method that is a token (RFC 9110 s5.6.2), and no control character
    anywhere — the line arrives cut at its first CR or LF. Nothing more
    lenient: str.split() takes NUL, VT, NBSP and a bare CR for separators, and
    whatever they separated was served (2026-12-06, --fuzz: case 11, seed 1).
    """
    if CONTROL.search(line):
        return None, "control character in the request line", None, None
    parts = line.split(" ")
    if len(parts) != 3 or not all(parts):
        return None, "malformed request line", None, None
    method, target, _version = parts
    if not TOKEN.fullmatch(method):
        return None, "malformed request line", None, None
    if method.upper() == "CONNECT":
        host, port = split_hostport(target, default_port=443)
        if host is None:
            return None, "bad CONNECT target", None, None
        return "connect", host, port, None
    if "://" in target:
        scheme, _, rest = target.partition("://")
        if scheme.lower() not in ("http", "https"):
            return None, f"scheme {scheme!r} not proxied", None, None
        authority, slash, path = rest.partition("/")
        if scheme.lower() == "https":
            # absolute-URI https cannot be relayed as plain HTTP: require CONNECT
            return None, "https needs CONNECT", None, None
        host, port = split_hostport(authority, default_port=80)
        if host is None:
            return None, "bad absolute-URI authority", None, None
        return "absolute", host, port, "/" + path if slash else "/"
    return None, "not a proxy request (origin-form target)", None, None


HOSTNAME = re.compile(r"[A-Za-z0-9_-]{1,63}(?:\.[A-Za-z0-9_-]{1,63})*")
PORT_DIGITS = re.compile(r"[0-9]{1,5}")
NUMERIC_LABEL = re.compile(r"0[xX][0-9a-fA-F]+|[0-9]+")


def strict_host(host):
    """True only for a strict hostname or a strict dotted-decimal IPv4 literal.

    A hostname: letters, digits, `-`, `_`, dots; labels of 1-63 characters;
    253 at most; no leading, trailing or empty (double-dot) label. A host
    whose last label is numeric (`127.1`, `0x7f.1`, a leading-zero octal part,
    a bare number) is read as an address by the resolver, so it is one only as
    a strict dotted decimal — nothing the allowlist checked can be read
    another way. Anything else is not a host.
    """
    if len(host) > 253 or not HOSTNAME.fullmatch(host):
        return False
    if not NUMERIC_LABEL.fullmatch(host.rpartition(".")[2]):
        return True
    try:
        ipaddress.IPv4Address(host)
    except ValueError:
        return False
    return True


def split_hostport(text, default_port):
    """Split `host:port`, `[v6]:port` or a bare host; (None, None) when bad.

    The host is only ever what `strict_host` accepts, or a bracketed IPv6
    literal that ipaddress accepts; the port is one to five ASCII digits.
    Anything else is refused HERE, as a bad target, and never shown to the
    resolver — which does not read the name the allowlist checked: C stops
    at a NUL, so `evil.example\x00.github.com` passed the allowlist as a
    subdomain of github.com and resolved to evil.example (confirmed on
    1eebe1f, 2026-12-06); the IDNA codec raises UnicodeError — not an
    OSError — for a long or non-ASCII label; int() raises on `²`, which
    str.isdigit() calls a digit.
    """
    bracketed = text.startswith("[")
    if bracketed:
        host, close, rest = text[1:].partition("]")
        if not close or not rest.startswith(":"):
            return None, None
        port = rest[1:]
        try:
            ipaddress.IPv6Address(host)
        except ValueError:
            return None, None
    elif text.count(":") == 1:
        host, port = text.split(":")
    elif ":" in text:
        return None, None  # bare IPv6 without brackets: not supported
    else:
        host, port = text, str(default_port)
    if not bracketed and not strict_host(host):
        return None, None
    if not PORT_DIGITS.fullmatch(port) or not 0 < int(port) < 65536:
        return None, None
    return host, int(port)


async def read_head(reader):
    """Read request line + headers up to the blank line.

    Returns (head, extra), or (None, b"") when the client gives up or the
    head is too large. `extra` is whatever was read beyond the blank line:
    the start of a TLS handshake after CONNECT, or of a request body. It
    belongs to the tunnel and must be forwarded — it used to be dropped,
    which stalls any client that does not wait for the reply first
    (independent review, 2026-12-05). The extra bytes are the ones already
    read; what arrives after the blank line is left in the reader, for the
    tunnel. A head is served only if it is complete before the bytes read
    exceed MAX_HEADER_BYTES, so the limit holds to within one read (4096).
    """
    head = b""
    while True:
        ends = []
        i = head.find(b"\r\n\r\n")
        if i >= 0:
            ends.append(i + 4)
        j = head.find(b"\n\n")
        if j >= 0:
            ends.append(j + 2)
        if ends:
            end = min(ends)
            return head[:end], head[end:]
        chunk = await reader.read(4096)
        if not chunk:
            return None, b""
        head += chunk
        if len(head) > MAX_HEADER_BYTES:
            return None, b""


def strip_proxy_headers(block):
    """Drop Proxy-* headers (line endings preserved): they are addressed to
    the proxy, not to the origin, and have no business travelling on."""
    keep = []
    for line in re.split(b"(?<=\n)", block):
        if line.split(b":", 1)[0].strip().lower().startswith(b"proxy-"):
            continue
        keep.append(line)
    return b"".join(keep)


def printable(text, limit=200):
    """A log field must not carry control characters (a request line can), and
    must not be long enough to flood the log (a 16 KiB head could be)."""
    out = "".join(c if 32 <= ord(c) < 127 else "?" for c in str(text))
    return out if len(out) <= limit else out[:limit] + "..."


NAT64_NETWORKS = (ipaddress.ip_network("64:ff9b::/96"), ipaddress.ip_network("64:ff9b:1::/48"))


def public_sockaddrs(infos):
    """Keep only (family, sockaddr) pairs whose address is a public unicast address.

    The allowlist is by name. A name that resolves to something on the site
    network (rebinding, a search domain, a split-horizon record) must not turn
    into a connection to the site network: private, loopback, link-local,
    reserved and multicast addresses are dropped here, and the connection is
    then made to the address that was checked — not to the name again.
    """
    kept = []
    for family, _stype, _proto, _canon, sockaddr in infos:
        ip = ipaddress.ip_address(sockaddr[0])
        # The standard library (3.12 here) calls the NAT64 translation prefixes
        # global; an address behind one can be anything. They are not candidates.
        if ip.version == 6 and any(ip in net for net in NAT64_NETWORKS):
            continue
        if ip.is_global and not ip.is_multicast and not ip.is_reserved:
            kept.append((family, sockaddr))
    return kept


class NonPublicAddress(Exception):
    """The allowed name resolves to no public address."""


async def resolve_public(host, port, timeout):
    """Resolve `host` and keep only its public addresses (raises NonPublicAddress)."""
    loop = asyncio.get_running_loop()
    try:
        infos = await asyncio.wait_for(loop.getaddrinfo(host, port, type=socket.SOCK_STREAM), timeout=timeout)
    except (OSError, TimeoutError) as exc:
        raise OSError("name did not resolve: %s" % exc.__class__.__name__) from exc
    candidates = public_sockaddrs(infos)
    if not candidates:
        raise NonPublicAddress("%s resolves to no public address" % host)
    return candidates


async def open_outbound(candidates, port, timeout):
    """Connect to one of the addresses that were checked — never to the name again."""
    last = None
    for family, sockaddr in candidates:
        try:
            return await asyncio.wait_for(
                asyncio.open_connection(sockaddr[0], port, family=family), timeout=timeout)
        except (OSError, TimeoutError) as exc:
            last = exc
    raise last


async def pipe(reader, writer):
    try:
        while True:
            data = await reader.read(65536)
            if not data:
                break
            writer.write(data)
            await writer.drain()
    except (ConnectionError, TimeoutError, OSError):
        pass
    finally:
        try:
            writer.close()
        except (ConnectionError, OSError):
            pass


class Proxy:
    def __init__(self, entries, log_fh, connect_timeout):
        self.entries = entries
        self.log_fh = log_fh
        self.connect_timeout = connect_timeout

    def record(self, verdict, host, port, note=""):
        line = "%s %s %s:%s%s\n" % (time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), verdict,
                                     printable(host), printable(port), (" " + printable(note)) if note else "")
        self.log_fh.write(line)
        self.log_fh.flush()

    async def handle(self, creader, cwriter):
        peer = cwriter.get_extra_info("peername")
        try:
            head, extra = await asyncio.wait_for(read_head(creader), timeout=30)
            if head is None:
                self.record("DENY", "?", "?", "no request head from %s" % (peer,))
                return
            cut = LINE_END.search(head)
            line, rest = head[:cut.start()].decode("latin-1"), head[cut.end():]
            kind, host, port, path = parse_target(line)
            if kind is None:
                self.record("DENY", "?", "?", host)   # host holds the reason
                cwriter.write(b"HTTP/1.1 400 Bad Request\r\nConnection: close\r\nContent-Length: 0\r\n\r\n")
                await cwriter.drain()
                return
            if not allowed(host, port, self.entries):
                self.record("DENY", host, port, "not on the allowlist")
                cwriter.write(b"HTTP/1.1 403 Forbidden\r\nConnection: close\r\nContent-Length: 0\r\n"
                              b"\r\n")
                await cwriter.drain()
                return
            try:
                candidates = await resolve_public(host, port, self.connect_timeout)
            except NonPublicAddress:
                self.record("DENY", host, port, "resolves to no public address")
                cwriter.write(b"HTTP/1.1 403 Forbidden\r\nConnection: close\r\nContent-Length: 0\r\n\r\n")
                await cwriter.drain()
                return
            except (OSError, TimeoutError) as exc:
                self.record("FAIL", host, port, "resolve: %s" % exc)
                cwriter.write(b"HTTP/1.1 502 Bad Gateway\r\nConnection: close\r\nContent-Length: 0\r\n\r\n")
                await cwriter.drain()
                return
            try:
                sreader, swriter = await open_outbound(candidates, port, self.connect_timeout)
            except (OSError, TimeoutError) as exc:
                self.record("FAIL", host, port, "connect from the host: %s" % exc.__class__.__name__)
                cwriter.write(b"HTTP/1.1 502 Bad Gateway\r\nConnection: close\r\nContent-Length: 0\r\n\r\n")
                await cwriter.drain()
                return
            self.record("ALLOW", host, port, kind)
            if kind == "connect":
                cwriter.write(b"HTTP/1.1 200 Connection established\r\n\r\n")
                await cwriter.drain()
                if extra:
                    swriter.write(extra)          # already read from the client: pass it on
                    await swriter.drain()
            else:
                # origin-form request line with the path from the absolute URI,
                # then every header line of the head — wherever the request
                # line ended (it used to be found with the first CRLF: a
                # request line ended by a bare LF lost its first header, the
                # Host; --fuzz, 2026-12-06).
                method = line.split(" ")[0]
                swriter.write(method.encode("latin-1") + b" " + path.encode("latin-1") + b" HTTP/1.1\r\n"
                              + strip_proxy_headers(rest) + extra)
                await swriter.drain()
            await asyncio.gather(pipe(creader, swriter), pipe(sreader, cwriter))
        except (ConnectionError, TimeoutError, OSError):
            pass
        except Exception as exc:
            # A fault of ours. Said so, in one clean line — never a traceback
            # into the decision log — and the client is closed (fail closed).
            self.record("DENY", "?", "?", "internal error: %s" % exc.__class__.__name__)
        finally:
            try:
                cwriter.close()
            except (ConnectionError, OSError):
                pass


def self_test():
    entries = [("github.com", None), ("deb.debian.org", 80), ("api.github.com", 443), ("exact.org", 8443),
               ("productionresultssa*.blob.core.windows.net", None)]
    cases = [
        ("productionresultssa10.blob.core.windows.net", 443, True),
        ("productionresultssa1.blob.core.windows.net", 80, True),
        ("productionresultssa10.blob.core.windows.net.evil.net", 443, False),
        ("evilproductionresultssa10.blob.core.windows.net", 443, False),
        ("someoneelsesaccount.blob.core.windows.net", 443, False),
        ("github.com", 443, True), ("github.com", 80, True), ("GITHUB.COM", 443, True),
        ("api.github.com", 443, True), ("raw.githubusercontent.com", 443, False),
        ("evilgithub.com", 443, False), ("github.com.evil.net", 443, False),
        ("deb.debian.org", 80, True), ("deb.debian.org", 443, False),
        ("api.github.com", 8443, False), ("exact.org", 8443, True), ("exact.org", 443, False),
        ("x.deb.debian.org", 80, True), ("", 443, False),
    ]
    for host, port, want in cases:
        got = allowed(host, port, entries)
        if got != want:
            raise SystemExit(f"ci-jobvm-egress: self-test: allowed({host!r},{port}) = {got}, want {want}")
    checks = [
        ("CONNECT api.github.com:443 HTTP/1.1", ("connect", "api.github.com", 443, None)),
        ("CONNECT github.com:80 HTTP/1.1", ("connect", "github.com", 80, None)),
        ("GET http://deb.debian.org/debian/dists/trixie/InRelease HTTP/1.1",
         ("absolute", "deb.debian.org", 80, "/debian/dists/trixie/InRelease")),
        ("GET http://deb.debian.org:8080/ HTTP/1.1", ("absolute", "deb.debian.org", 8080, "/")),
    ]
    for line, want in checks:
        got = parse_target(line)
        if got != want:
            raise SystemExit(f"ci-jobvm-egress: self-test: parse({line!r}) = {got}, want {want}")
    def infos(*addrs):
        fam = socket.AF_INET6 if ":" in addrs[0] else socket.AF_INET
        return [(fam, socket.SOCK_STREAM, 6, "", (a, 443)) for a in addrs]
    pub, v6 = "9.9.9.9", "2620:fe::fe"  # leak-ok: Quad9 public resolvers, the "public" fixtures
    for addrs, want in ((("10.0.0.1",), 0), (("127.0.0.1",), 0), (("169.254.169.254",), 0),
                        (("192.168.13.1",), 0), (("100.64.0.1",), 0), (("224.0.0.1",), 0),  # leak-ok: CGNAT shared space and multicast, unroutable filter fixtures
                        (("::1",), 0), (("fe80::1",), 0), ((pub,), 1), ((v6,), 1),
                        (("10.0.0.1", pub, "::1"), 1)):
        got = len(public_sockaddrs(infos(*addrs)))
        if got != want:
            raise SystemExit(f"ci-jobvm-egress: self-test: public_sockaddrs({addrs}) kept {got}, want {want}")
    nat64 = "64:ff9b::a9fe:a9fe"           # the well-known NAT64 prefix in front of 169.254.169.254
    if public_sockaddrs(infos(nat64)):
        raise SystemExit("ci-jobvm-egress: self-test: a NAT64-translated address was kept")
    print("ci-jobvm-egress: self-test: %d address-filter cases" % 12)
    # An independent review's corpus (2026-12-05): every line must be refused,
    # by the allowlist's label-boundary match, before anything is resolved.
    refused = [
        "CONNECT github.com.evil.example:443 HTTP/1.1", "CONNECT evil.example@github.com:443 HTTP/1.1",
        "CONNECT github.com@evil.example:443 HTTP/1.1", "CONNECT github.com.:443 HTTP/1.1",
        "CONNECT [::ffff:127.0.0.1]:443 HTTP/1.1", "CONNECT [64:ff9b::a9fe:a9fe]:80 HTTP/1.1",
        "CONNECT 2852039166:80 HTTP/1.1", "CONNECT 0x7f.1:80 HTTP/1.1", "CONNECT 0177.0.0.1:80 HTTP/1.1",  # leak-ok: octal for 127.0.0.1, an adversarial request-line fixture
        "CONNECT 127.1:80 HTTP/1.1", "GET http://user@deb.debian.org/ HTTP/1.1",
        "GET http://evil.example@deb.debian.org/ HTTP/1.1", "GET http://deb.debian.org@evil.example/ HTTP/1.1",
        "GET http://[::1]/ HTTP/1.1",
    ]
    for line in refused:
        kind, host, port, _path = parse_target(line)
        if kind is not None and allowed(host, port, entries):
            raise SystemExit(f"ci-jobvm-egress: self-test: {line!r} passed the allowlist as {host!r}")
    print("ci-jobvm-egress: self-test: %d adversarial request lines refused" % len(refused))
    # A host is only what strict_host accepts (2026-12-06: `evil.example\x00.github.com`
    # passed the allowlist as a subdomain of github.com while the resolver, reading a C
    # string, saw only evil.example). Refused by the parser, as a bad target.
    long_label = "a" * 64
    bad_hosts = [
        "evil.example\x00.github.com", "127.0.0.1\x00.github.com", "169.254.169.254\x00.github.com", "1.1.1.1\x00.github.com",
        "github.com\x00", "\x00github.com",
        long_label + ".github.com", "x" * 254, "x\x80.github.com", "x\xfftwo.github.com", "x\x1b.github.com",
        "github .com", " github.com", "github.com ", "github.com/", "github.com/x", "gi/thub.com", "github.com.",
        "github.com..", ".github.com", "gi..thub.com", "[github.com]", "user@github.com",
        "127.1", "0x7f.1", "0177.0.0.1", "2852039166", "1.2.3", "1.2.0x7f", "1.2.3.4.5", "256.1.1.1",  # leak-ok: octal for 127.0.0.1, a parser fixture
        "[v1.foo]:443", "[]:443",
    ]
    for host in bad_hosts:
        for text in (host + ":443", host):
            if split_hostport(text, default_port=443) != (None, None):
                raise SystemExit(f"ci-jobvm-egress: self-test: {text!r} was taken for a host")
        kind, _host, _port, _path = parse_target("CONNECT %s:443 HTTP/1.1" % host)
        # (a host with a space in it is two tokens on a request line: split_hostport, above, is its test)
        if kind is not None and not any(c.isspace() for c in host):
            raise SystemExit(f"ci-jobvm-egress: self-test: CONNECT %s:443 was served" % (host,))
    good = [("github.com:443", ("github.com", 443)), ("github.com", ("github.com", 443)),
            ("GITHUB.COM:80", ("GITHUB.COM", 80)), ("a_b.github.com:8080", ("a_b.github.com", 8080)),
            ("a" * 63 + ".github.com:443", ("a" * 63 + ".github.com", 443)),
            ("203.0.113.9:80", ("203.0.113.9", 80)), ("0.0.0.0:1", ("0.0.0.0", 1)),   # leak-ok: RFC 5737 and the unspecified address, parser fixtures
            ("[2620:fe::fe]:443", ("2620:fe::fe", 443)), ("[::ffff:127.0.0.1]:80", ("::ffff:127.0.0.1", 80))]
    bad_ports = ["github.com:\xb2", "github.com:" + "9" * 5000, "github.com:-1", "github.com:65536", "github.com:0"]
    for text, want in good + [(text, (None, None)) for text in bad_ports]:
        got = split_hostport(text, default_port=443)
        if got != want:
            raise SystemExit(f"ci-jobvm-egress: self-test: split_hostport({text!r}) = {got}, want {want}")
    print("ci-jobvm-egress: self-test: %d bad hosts and %d bad ports refused by the parser; %d good ones taken"
          % (2 * len(bad_hosts), len(bad_ports), len(good)))
    # The real handler, against a local server standing in for the origin:
    # bytes read past the head must travel on, Proxy-* headers must not, and
    # a control character in a request line must not reach the log.
    import io
    import threading

    received, port, ready, resolved = [], [], threading.Event(), []

    def serve():
        """One origin: accepts one connection, keeps what it was sent."""
        srv = socket.socket()
        srv.bind(("127.0.0.1", 0))
        port.append(srv.getsockname()[1])
        srv.listen(1)
        srv.settimeout(10)
        ready.set()
        try:
            conn, _ = srv.accept()
        except OSError:
            srv.close()
            return
        conn.settimeout(10)
        data = b""
        try:
            while True:
                chunk = conn.recv(4096)
                if not chunk:
                    break
                data += chunk
        except OSError:
            pass
        conn.close()
        srv.close()
        received.append(data)

    class Client:
        """What handle() needs from the client's writer: collect, never block."""

        def __init__(self):
            self.out = b""

        def get_extra_info(self, name):
            return ("127.0.0.1", 1)

        def write(self, data):
            self.out += data

        async def drain(self):
            pass

        def close(self):
            pass

    async def exchange(request, entries):
        """One request through Proxy.handle: (what the origin received, what
        the client was sent, what was logged). The origin is started only
        when the handler tries to connect — a request denied before that
        needs no server."""
        global resolve_public, open_outbound
        received.clear()
        port.clear()
        ready.clear()
        resolved.clear()

        async def fake_outbound(candidates, port_, timeout):
            thread = threading.Thread(target=serve, daemon=True)
            thread.start()
            while not ready.wait(0.01):
                await asyncio.sleep(0)
            reader, writer = await asyncio.open_connection("127.0.0.1", port[0])
            threads.append(thread)
            return reader, writer

        async def fake_resolve(host, port_, timeout):
            """The stub resolver: writes down every name it is asked for."""
            resolved.append((host, port_))
            await asyncio.sleep(0)
            return [(socket.AF_INET, ("127.0.0.1", port_))]

        threads = []
        saved = resolve_public, open_outbound
        resolve_public = fake_resolve
        open_outbound = fake_outbound
        try:
            log = io.StringIO()
            reader = asyncio.StreamReader()
            reader.feed_data(request)
            reader.feed_eof()
            client = Client()
            await Proxy(entries, log, 5).handle(reader, client)
        finally:
            resolve_public, open_outbound = saved
        for thread in threads:
            thread.join(10)
        return (received[-1] if received else b""), client.out, log.getvalue()

    async def handler_checks():
        def need(cond, what):
            if not cond:
                raise SystemExit("ci-jobvm-egress: self-test: " + what)

        # CONNECT, with the client's first bytes already behind the head
        got, out, _log = await exchange(b"CONNECT github.com:443 HTTP/1.1\r\n\r\nCLIENT-HELLO",
                                        [("github.com", None)])
        need(out.startswith(b"HTTP/1.1 200"), "CONNECT was not established")
        need(got == b"CLIENT-HELLO", "bytes read past a CONNECT head did not travel on: %r" % got)
        # plain HTTP: Proxy-* headers do not travel, the body does
        got, out, _log = await exchange(
            b"POST http://deb.debian.org/x HTTP/1.1\r\nHost: deb.debian.org\r\nProxy-Connection: keep-alive\r\n"
            b"Content-Length: 5\r\n\r\nabcde", [("deb.debian.org", 80)])
        need(got == b"POST /x HTTP/1.1\r\nHost: deb.debian.org\r\nContent-Length: 5\r\n\r\nabcde",
             "the origin received %r" % got)
        # a control character in a request line does not reach the log
        got, out, log = await exchange(b"GET http://deb\x1b[2J.debian.org/ HTTP/1.1\r\n\r\n",
                                       [("deb.debian.org", 80)])
        need("\x1b" not in log and "DENY" in log, "a control character reached the log: %r" % log)
        # A control character anywhere in a request line refuses it, before
        # anyone is asked (2026-12-06, --fuzz). Each of these was served: NUL,
        # VT, NBSP and a bare CR were taken for separators.
        for request in (b"GET http://deb.debian.org/\x00 HTTP/1.1\r\n\r\n",
                        b"GET\x00 http://deb.debian.org/ HTTP/1.1\r\n\r\n",
                        b"GET http://deb.debian.org/ HTTP/1.1\x00\r\n\r\n",
                        b"GET\thttp://deb.debian.org/\tHTTP/1.1\r\n\r\n",
                        b"GET\x0bhttp://deb.debian.org/\x0bHTTP/1.1\r\n\r\n",
                        b"GET http://deb.debian.org/\xa0HTTP/1.1\r\n\r\n",
                        b"GET http://deb.debian.org/\r HTTP/1.1\r\n\r\n",
                        b"CONNECT github.com:443 HTTP/1.1\x1b[2J\r\n\r\n"):
            got, out, log = await exchange(request, [("deb.debian.org", 80), ("github.com", None)])
            need(not resolved, "the resolver was asked for %r (request %r)" % (resolved, request))
            need(got == b"" and not out.startswith(b"HTTP/1.1 200"), "%r was served: %r" % (request, got))
            need("DENY" in log and "ALLOW" not in log, "%r was not denied: %r" % (request, log))
            need(not any(ord(c) < 32 and c != "\n" for c in log), "a control character reached the log: %r" % log)
        # The request line may end with a bare LF while the headers end with
        # CRLF: nothing of the head is lost, the Host included (--fuzz).
        got, out, _log = await exchange(b"GET http://deb.debian.org/x HTTP/1.1\nHost: deb.debian.org\r\n"
                                        b"X-Keep: yes\r\nProxy-Connection: x\r\n\r\nbody",
                                        [("deb.debian.org", 80)])
        need(got == b"GET /x HTTP/1.1\r\nHost: deb.debian.org\r\nX-Keep: yes\r\n\r\nbody",
             "the origin received %r" % got)
        # A fault of ours inside the handler is logged as such — one clean
        # line, no traceback — and the client gets nothing.
        global parse_target
        saved_parse = parse_target

        def broken_parse(line):
            raise ValueError("self-test: a fault of ours")

        parse_target = broken_parse
        try:
            got, out, log = await exchange(b"CONNECT github.com:443 HTTP/1.1\r\n\r\n", [("github.com", None)])
        finally:
            parse_target = saved_parse
        need("internal error: ValueError" in log and "ALLOW" not in log and got == b"",
             "a fault inside the handler was not logged as such: %r" % log)
        need(len(printable("x" * 500)) <= 204 and printable("a\x1bb") == "a?b",
             "a log field is not bounded and cleaned")

        # A host with a NUL in it ends in an allowlisted name and resolves as
        # what precedes the NUL: it must be refused before anyone is asked.
        for target in ("evil.example\x00.github.com:443", "127.0.0.1\x00.github.com:443",
                       "169.254.169.254\x00.github.com:443", "a" * 64 + ".github.com:443", "github.com:\xb2"):
            got, out, log = await exchange(("CONNECT %s HTTP/1.1\r\n\r\nCLIENT-HELLO" % target).encode("latin-1"),
                                           [("github.com", None)])
            need(not resolved, "the resolver was asked for %r" % (resolved,))
            need(got == b"" and not out.startswith(b"HTTP/1.1 200"), "CONNECT %r was established: %r" % (target, got))
            need("DENY" in log and "ALLOW" not in log, "CONNECT %r was not denied: %r" % (target, log))

    asyncio.run(handler_checks())
    print("ci-jobvm-egress: self-test: bytes past the head travel on; Proxy-* headers do not; "
          "the log carries no control characters; a bad host is never resolved; "
          "a control character in a request line refuses it (8); a bare LF loses no header; "
          "a fault of ours is one clean line")
    for line in ("GET /index.html HTTP/1.1", "GET https://github.com/ HTTP/1.1", "CONNECT bad:x HTTP/1.1",
                 "CONNECT [::1]:99999 HTTP/1.1", "GARBAGE", "CONNECT a:1 b c HTTP/1.1"):
        if parse_target(line)[0] is not None:
            raise SystemExit(f"ci-jobvm-egress: self-test: {line!r} must be refused")
    print("ci-jobvm-egress: self-test ok (%d allowlist cases, %d request lines)" % (len(cases), len(checks) + 6))
    return 0


# ------------------------------------------------------------------ fuzz
#
# A seeded randomised test of the request path, in one process: no network,
# no root, no VM. The origin is a stub and the resolver is a stub that writes
# down every name it is asked for; a tripwire on socket connect and on
# getaddrinfo records any attempt to reach anything else. One case is one
# client payload, delivered in fragments, through the real read_head and
# Proxy.handle. Every invariant is checked against a reference written here,
# never against the code under test. Cases are a pure function of the seed:
# the same seed replays the same payload at the same case number.

FUZZ_ENTRIES = [("github.com", None), ("deb.debian.org", 80), ("api.github.com", 443), ("exact.org", 8443),
                ("productionresultssa*.blob.core.windows.net", None), ("private.example", 443), ("nx.example", 443)]
FUZZ_DEAD_NAMES = ("private.example", "nx.example")   # the resolver stub: no public address / no answer
FUZZ_REFUSED_PORT = 8443                             # the origin stub refuses this port: FAIL, no ALLOW
FUZZ_MIN_CASES = 200000
FUZZ_MAX_LOG_LINE = 400

INVARIANTS = {
    1: "parse_target never raises, and serves only a syntactically valid target",
    2: "read_head ends at the first blank line and loses nothing",
    3: "Proxy.handle never raises and always returns",
    4: "the origin receives bytes only after an ALLOW: a tunnel's first bytes, or a clean request",
    5: "ALLOW is logged, and the resolver asked, only for a host/port the allowlist accepts",
    6: "the log carries no control character",
    7: "nothing is connected to but the stub origin",
    8: "a well-formed allowlisted request is served, and every connection gets a decision",
}

REF_WS = b" \t\n\r\x0b\x0c"
REF_EOL = re.compile(rb"\r\n|\n|\r")
REF_CONTROL = re.compile(r"[\x00-\x1f\x7f]")
REF_TOKEN = re.compile(r"[!#$%&'*+\-.^_`|~0-9A-Za-z]+")
REF_IPV4 = re.compile(r"(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])(\.(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])){3}")


def ref_head_end(data):
    """Where the first blank line ends in `data` (CRLF CRLF, or LF LF), or None."""
    ends = []
    i = data.find(b"\r\n\r\n")
    if i >= 0:
        ends.append(i + 4)
    j = data.find(b"\n\n")
    if j >= 0:
        ends.append(j + 2)
    return min(ends) if ends else None


def ref_split(payload, chunks):
    """The reference of read_head: what the head and the extra bytes are when
    `payload` arrives as `chunks` (a read hands out at most 4096 bytes). The
    head is served only if it is complete before the bytes read exceed
    MAX_HEADER_BYTES, and only if the client has not closed first. The extra
    bytes are the ones already read past the blank line; what arrives later
    stays in the reader for the tunnel."""
    sizes = []
    for chunk in chunks:
        while chunk:
            sizes.append(min(len(chunk), 4096))
            chunk = chunk[4096:]
    have = 0
    for size in sizes + [0]:
        end = ref_head_end(payload[:have])
        if end is not None:
            return payload[:end], payload[end:have]
        if size == 0:
            return None, b""
        have += size
        if have > MAX_HEADER_BYTES:
            return None, b""
    return None, b""


def ref_is_host(host):
    """A name — labels of letters, digits, `-`, `_` — or, when the last label
    is numeric, a strict dotted-decimal IPv4 literal."""
    if len(host) > 253:
        return False
    labels = host.split(".")
    if any(not re.fullmatch(r"[A-Za-z0-9_-]{1,63}", label) for label in labels):
        return False
    if not re.fullmatch(r"[0-9]+|0[xX][0-9a-fA-F]+", labels[-1]):
        return True
    return REF_IPV4.fullmatch(host) is not None


def ref_hostport(authority, default_port):
    """The reference of split_hostport: (host, port), or None."""
    if authority.startswith("["):
        m = re.fullmatch(r"\[([^\[\]]+)\]:([0-9]{1,5})", authority)
        if not m:
            return None
        try:
            ipaddress.IPv6Address(m[1])
        except ValueError:
            return None
        host, port = m[1], m[2]
    elif authority.count(":") <= 1:
        host, sep, port = authority.partition(":")
        if not ref_is_host(host):
            return None
        if not sep:
            port = str(default_port)
    else:
        return None
    if not re.fullmatch(r"[0-9]{1,5}", port) or not 0 < int(port) < 65536:
        return None
    return host, int(port)


def ref_parse(line):
    """The reference of parse_target on a request line (the bytes up to its
    end). None for anything that must not be served: a control character
    anywhere, anything but exactly three single-space separated fields, a
    method that is not a token, a target that is not a strict host and port,
    a scheme other than http for an absolute URI (https is refused on purpose:
    it needs CONNECT)."""
    text = line.decode("latin-1")
    if REF_CONTROL.search(text):
        return None
    parts = text.split(" ")
    if len(parts) != 3 or not all(parts):
        return None
    method, target, _version = parts
    if not REF_TOKEN.fullmatch(method):
        return None
    if method.upper() == "CONNECT":
        got = ref_hostport(target, 443)
        return {"kind": "connect", "method": method, "host": got[0], "port": got[1], "path": None} if got else None
    scheme, sep, rest = target.partition("://")
    if sep and scheme.lower() == "http":
        authority, slash, tail = rest.partition("/")
        got = ref_hostport(authority, 80)
        if got:
            return {"kind": "absolute", "method": method, "host": got[0], "port": got[1],
                    "path": "/" + tail if slash else "/"}
    return None


def ref_allowed(host, port, entries):
    """The reference of allowed(): a strict name an entry speaks about, at a
    port the entry admits."""
    host = host.lower()
    if not ref_is_host(host):
        return False
    for entry, entry_port in entries:
        if port not in (DEFAULT_PORTS if entry_port is None else (entry_port,)):
            continue
        if "*" in entry:
            if fnmatch.fnmatchcase(host, entry):
                return True
        elif host == entry or host.endswith("." + entry):
            return True
    return False


def ref_relay(head, ref, extra):
    """What the origin must receive for an allowed absolute request: the
    request line (HTTP/1.1, origin-form), then every line of the head after
    it that is not a Proxy-* header, then the extra bytes."""
    m = REF_EOL.search(head)
    kept = [line for line in re.split(b"(?<=\n)", head[m.end():])
            if not line.split(b":", 1)[0].lstrip(REF_WS).lower().startswith(b"proxy-")]
    return b" ".join((ref["method"].encode("latin-1"), ref["path"].encode("latin-1"), b"HTTP/1.1\r\n")) + b"".join(kept) + extra


def ref_request_fault(data):
    """None when the origin's copy of a request is clean, else what is wrong
    with it: its request line must be well-formed and carry no control
    character, and no header before the blank line may be a Proxy-* one."""
    m = re.match(rb"([!#$%&'*+\-.^_`|~0-9A-Za-z]+) (/[^ \t\r\n\x00-\x1f\x7f]*) HTTP/1\.1\r\n", data)
    if not m:
        return "the request line %r is not well-formed" % data[:80]
    for line in re.split(rb"(?<=\n)", data[m.end():]):
        if line.strip(b"\r\n") == b"":
            break
        if line.split(b":", 1)[0].lstrip(REF_WS).lower().startswith(b"proxy-"):
            return "a Proxy-* header reached the origin: %r" % line[:60]
    return None


def same_host(a, b):
    try:
        return ipaddress.IPv6Address(a) == ipaddress.IPv6Address(b)
    except ValueError:
        return a.lower() == b.lower()


def short(data, cap=120):
    text = repr(data)
    return text if len(text) <= cap else text[:cap - 4] + "..." + text[-1]


class FuzzFailure(Exception):
    def __init__(self, number, detail, payload, log):
        super().__init__(detail)
        self.number, self.detail, self.payload, self.log = number, detail, payload, log


class Feeder:
    """What read_head and handle read from: the payload in the planned
    fragments, then end of file."""

    def __init__(self, chunks):
        self.chunks = list(chunks)

    async def read(self, n=-1):
        await asyncio.sleep(0)
        if not self.chunks:
            return b""
        chunk = self.chunks[0]
        if n is not None and n >= 0 and len(chunk) > n:
            self.chunks[0] = chunk[n:]
            return chunk[:n]
        del self.chunks[0]
        return chunk


class Log(io.StringIO):
    """The decision log, as handle() writes it."""

    def __init__(self, fuzz):
        super().__init__()
        self.fuzz = fuzz

    def write(self, text):
        if " ALLOW " in text:
            self.fuzz.allow_logged = True
        return super().write(text)


class Writer:
    """The client, or the origin: what handle() writes to."""

    def __init__(self, fuzz, origin=False):
        self.fuzz, self.origin, self.out, self.closed = fuzz, origin, b"", False

    def get_extra_info(self, name):
        return ("127.0.0.1", 1)

    def write(self, data):
        if self.origin and not self.fuzz.allow_logged:
            self.fuzz.need(4, False, "the origin received %s before an ALLOW was logged" % short(data))
        self.out += data

    async def drain(self):
        await asyncio.sleep(0)

    def close(self):
        self.closed = True


class Fuzzer:
    SHAPES = ["plain"] * 8 + ["nul", "eol", "multi", "oversize", "empty", "bare-cr", "long"]
    METHODS = ([b"GET"] * 12 + [b"POST", b"HEAD", b"PUT", b"OPTIONS", b"DELETE", b"PATCH", b"M-SEARCH", b"get"]
               + [b"g\x00et", b"", b"GE T", b"\x0bGET", b"GET\x00", b" CONNECT", b"\xff\xfe", b"a" * 40])
    SEPARATORS = [b" "] * 24 + [b"\t", b"\x0b", b"\x0c", b"\x1c", b"\x1f", b"\x85", b"\xa0", b"  ", b" " * 9, b""]
    VERSIONS = ([b"HTTP/1.1"] * 12 + [b"HTTP/1.0", b"HTTP/2", b"HTTP/9.9", b"http/1.1"]
                + [b"HTTP/1.1\x00", b"", b"X", b"\xff", b"HTTP/1.1\x1b[2J", b"HTTP/1.1 "])
    SCHEMES = ([b"http://"] * 17 + [b"https://", b"HTTP://", b"ftp://", b"http:/", b"http:///"]
               + [b"//", b"://", b"http:\\\\", b"http:\x00//"])
    USERINFO = [b""] * 17 + [b"user@", b"evil.example@", b"github.com@", b":@", b"user:pass@", b"@", b":"]
    PATHS = ([b"", b"/", b"/x", b"/a/b?c=d#e"] * 2 + [b"/%2e%2e/", b"/*", b"/index.html?q=1", b"/debian/dists/trixie/InRelease"]
             + [b"/\x00", b"/\x1b[2J", b"/a b", b"/a\rb", b"/\xa0", b"/" + b"w" * 1500, b"/\xff\xfe", b"/\x7f", b"/\x0b"])
    HOSTS = ([b"github.com"] * 6 + [b"api.github.com"] * 3 + [b"deb.debian.org"] * 4 + [b"exact.org"] * 2
             + [b"productionresultssa10.blob.core.windows.net"] * 2
             + [b"ProductionResultsSa10.Blob.Core.Windows.NET", b"private.example", b"nx.example", b"evil.example",
                b"github.com.evil.example", b"evilproductionresultssa10.blob.core.windows.net", b"github.com@",
                b"user@github.com", b"github.com.", b".github.com", b"gi..thub.com", b"github_com", b"-github.com",
                b"xn--evil-3wa.example", b"b\xc3\xbccher.example", b"\xff\xfe.github.com",
                b"a" * 63 + b".github.com", b"a" * 64 + b".github.com", b"a" * 300, b"x" * 254]
             + [b"[2620:fe::fe]", b"[::ffff:203.0.113.9]", b"[64:ff9b::203.0.113.9]", b"[::1]",
                b"[::ffff:127.0.0.1]", b"[fe80::1%25eth0]", b"[2001:db8::1]", b"[v1.foo]", b"[github.com]", b"[]",
                b"[::ffff:7f00:1]", b"[2620:fe::fe]:443"]
             + [b"::ffff:203.0.113.9", b"64:ff9b::203.0.113.9", b"203.0.113.9", b"192.0.2.9", b"198.51.100.9",
                b"127.1", b"0x7f.1", b"0177.0.0.1", b"2852039166", b"1.2.3", b"127.0.0.1", b"10.1.2.3",   # leak-ok: octal for 127.0.0.1, a fuzz fixture
                b"169.254.169.254", b"192.168.1.1", b"1.1.1.1", b"9.9.9.9", b"0.0.0.0"])
    JUNK = [b"\x00", b"\x00", b"\x1b", b"\x7f", b"\x0b", b"\xa0", b"\x85", b"\xb2", b"\xff", b"\x80", b"\xc2\xa9",
            b" ", b"/", b"@", b":", b"[", b"]", b"#"]
    PORTS = ([b""] * 6 + [b":443"] * 5 + [b":80"] * 4 + [b":00080", b":8080", b":8443", b":1", b":0", b":65535"]
             + [b":65536", b":99999", b":abc", b":-1", b":+80", b":\xb2", b":\xb3", b": ", b":", b"::443", b":443\x00"])
    GOOD_HOSTS = [b"github.com"] * 3 + [b"api.github.com"] * 2 + [b"deb.debian.org"] * 3 + [b"exact.org"] * 2 \
        + [b"productionresultssa10.blob.core.windows.net"] * 2 + [b"private.example", b"nx.example"]
    HEADERS = [b"Host", b"host", b"HOST", b"Proxy-Authorization", b"Proxy-Connection", b"proxy-connection",
               b"PROXY-AUTHORIZATION", b"Proxy-", b"Proxy", b"X-Proxy-Thing", b"X-Forwarded-For",
               b"Content-Length", b"Transfer-Encoding", b"Connection", b"User-Agent", b"Cookie", b"Authorization",
               b"", b" ", b"\x1bProxy-Connection", b"\rProxy-Connection", b"Proxy-Connection ",
               b"Proxy Connection", b"proxy\x00-connection", b"X-Nul", b"\xff"]
    VALUES = [b"x", b"deb.debian.org", b"evil.example", b"github.com:443", b"keep-alive", b"close", b"5",
              b"chunked", b"Basic dXNlcjpwYXNz", b"a\rb", b"a\x00b", b"a\x1b[31mb", b"L" * 100, b"", b" "]
    EXTRAS = [b""] * 6 + [b"CLIENT-HELLO", b"\x16\x03\x01\x00\x05\x01\x00\x00\x01\x00", b"abcde", b"x" * 300,
                          b"GET /second HTTP/1.1\r\nHost: deb.debian.org\r\nProxy-Connection: x\r\n\r\n",
                          b"CONNECT evil.example:443 HTTP/1.1\r\n\r\n"]
    ALPHABET = b"GETHTTP/:. \x00\r\n\t\x1b\xa0\xff0123conect"

    def __init__(self, seed):
        self.rng = random.Random(seed)
        self.entries = FUZZ_ENTRIES
        self.proxy = Proxy(self.entries, None, 5)
        self.counts = {}

    # ---- the generator: a pure function of the seed
    def gen(self):
        r = self.rng
        shape = r.choice(self.SHAPES)
        if shape == "empty":
            return b"", [b""]
        if shape == "nul":
            junk = bytes(r.choice(b"\x00\x1b\x7f\x0b\x85\xa0") for _ in range(r.randrange(0, 6)))
            line = (r.choice([b"CONNECT ", b"GET http://", b"GET http://deb.debian.org", b"CONNECT github.com",
                              b"GET http://github.com:443/"]) + junk
                    + r.choice([b" HTTP/1.1", b"", b":443 HTTP/1.1"]))
        elif shape == "long":
            line = (r.choice([b"CONNECT ", b"GET http://"])
                    + bytes(r.choice(b"ab9.-_\x00") for _ in range(r.randrange(60, 400)))
                    + r.choice([b":443 HTTP/1.1", b"/ HTTP/1.1", b" HTTP/1.1"]))
        else:
            line = self.gen_line()
        if shape == "eol":
            line_eol, blank = b"\n", b"\r\n"
        elif shape == "bare-cr":
            line_eol, blank = b"\r", r.choice([b"\r\n", b"\n", b"\r"])
        else:
            line_eol = r.choice([b"\r\n"] * 9 + [b"\n"] * 2 + [b"\r", b""])
            blank = r.choice([b"\r\n"] * 10 + [b"\n"] * 3 + [b""])
        payload = line + line_eol + self.gen_headers(shape) + blank
        if shape != "bare-cr":
            payload += self.gen_extra(shape)
        return payload, self.plan(payload)

    def gen_line(self):
        r = self.rng
        sep, version = r.choice(self.SEPARATORS), r.choice(self.VERSIONS)
        what = r.choice(["connect"] * 5 + ["absolute"] * 7 + ["origin"] * 2 + ["other"] * 2 + ["junk"] * 1)
        if what == "junk":
            return bytes(r.choice(self.ALPHABET) for _ in range(r.randrange(0, 40)))
        host, port = self.gen_hostport()
        if what == "connect":
            method = r.choice([b"CONNECT"] * 6 + [b"connect", b"CONNECT\x00", b"C O N N E C T", b"\x0bCONNECT"])
            return method + sep + host + port + sep + version
        if what == "absolute":
            scheme = r.choice(self.SCHEMES)
            if scheme.startswith(b"http://"):
                scheme += r.choice(self.USERINFO)
            return r.choice(self.METHODS) + sep + scheme + host + port + r.choice(self.PATHS) + sep + version
        if what == "origin":
            return (r.choice(self.METHODS) + sep
                    + r.choice([b"/", b"/index.html", b"*", b"http://", b"index.html", b"/\x00"]) + sep + version)
        return r.choice([b"CONNECT ", b"CONNECT", b"GET  ", b"\x00", b" ", b"\t",
                         b"GET\thttp://deb.debian.org/\tHTTP/1.1", b"CONNECT\x0bgithub.com:443\x0bHTTP/1.1",
                         b"GET http://deb.debian.org/\xa0HTTP/1.1", b"GET\x00 http://deb.debian.org/ HTTP/1.1",
                         b"GET http://deb.debian.org/\x00 HTTP/1.1", b"GET http://deb\x1b[2J.debian.org/ HTTP/1.1",
                         b"GET http://deb.debian.org/ HTTP/1.1\x00", b"CONNECT github.com:\xb2 HTTP/1.1",
                         b"CONNECT " + b"a" * 64 + b".github.com:443 HTTP/1.1",
                         b"CONNECT evil.example\x00.github.com:443 HTTP/1.1"])

    def gen_hostport(self):
        r = self.rng
        if r.random() < 0.6:
            host, port = r.choice(self.GOOD_HOSTS), r.choice(self.PORTS)
            if host == b"exact.org" and r.random() < 0.6:
                port = b":8443"                # the one port its entry admits: the origin stub refuses it
            return host, port
        host = r.choice(self.HOSTS)
        for _ in range(r.choice([0, 0, 1, 1, 2])):
            pick = r.random()
            if pick < 0.4 and not host.startswith(b"["):
                at = r.randrange(len(host) + 1)
                host = host[:at] + r.choice(self.JUNK) + host[at:]
            elif pick < 0.7:
                host = host.upper()
            elif pick < 0.85:
                host = host + b"." * r.choice([1, 2])
            elif not host.startswith(b"[") and b":" not in host:
                host = b"[" + host + b"]"
        return host, r.choice(self.PORTS)

    def gen_headers(self, shape):
        r = self.rng
        eols = ([b"\r"] * 6 + [b"\r\n"] if shape == "bare-cr"
                else [b"\r\n"] * 5 + [b"\n"] * 4 if shape == "eol"
                else [b"\r\n"] * 8 + [b"\n", b"\r", b""])
        out = []
        for _ in range(r.choice([0, 1, 1, 2, 2, 3, 3, 4, 6])):
            value = r.choice(self.VALUES)
            if shape == "oversize" and not out:
                value = b"L" * r.choice([15900, 16000, 16100, 16200, 16300, 16350, 16370, 16380, 16400, 17000, 20000, 20400, 21000, 25000])
            out.append(r.choice(self.HEADERS) + r.choice([b":", b":", b":", b" :", b": ", b""]) + value
                       + r.choice(eols))
        return b"".join(out)

    def gen_extra(self, shape):
        r = self.rng
        if shape == "multi":
            return r.choice([b"CONNECT github.com:443 HTTP/1.1\r\nHost: github.com\r\n\r\nTLS",
                             b"GET http://deb.debian.org/x HTTP/1.1\r\nHost: deb.debian.org\r\nProxy-Connection: x\r\n\r\nbody"])
        if r.random() < 0.1:
            return bytes(r.randrange(256) for _ in range(r.randrange(0, 64)))
        return r.choice(self.EXTRAS)

    def plan(self, payload):
        """How the payload arrives: random fragments; usually a fragment ends
        exactly where the head does, so that what follows is a later read."""
        r = self.rng
        cuts = {0, len(payload)}
        if len(payload) > 1:
            for _ in range(r.choice([0, 1, 1, 2, 3])):
                cuts.add(r.randrange(1, len(payload)))
            if r.random() < 0.12:
                cuts.update(range(1, min(len(payload), 120)))      # byte by byte
        end = ref_head_end(payload)
        if r.random() < 0.9 and end is not None and 0 < end < len(payload):
            cuts.add(end)
        pts = sorted(cuts)
        return [payload[a:b] for a, b in zip(pts, pts[1:])] or [b""]

    # ---- one case
    def need(self, number, ok, detail):
        if not ok and not self.violations:
            self.violations.append((number, detail))

    async def case(self, payload, chunks):
        self.log = Log(self)
        self.allow_logged, self.origin, self.candidates = False, None, None
        self.resolve_calls, self.outbound_calls, self.connects, self.resolver_hits = [], 0, [], []
        self.violations = []
        self.proxy.log_fh = self.log
        try:
            await self.run(payload, chunks)
        except FuzzFailure:
            raise
        except Exception as exc:               # a bug in the fuzz test itself: reported as such
            raise FuzzFailure(0, "the fuzz test itself raised %s: %s" % (exc.__class__.__name__, exc),
                              payload, self.log.getvalue()) from exc
        if self.violations:
            number, detail = self.violations[0]
            raise FuzzFailure(number, detail, payload, self.log.getvalue())

    async def stub_resolve(self, host, port, timeout):
        self.resolve_calls.append((host, port))
        await asyncio.sleep(0)
        if host.lower() == "private.example":
            raise NonPublicAddress("stub: no public address")
        if host.lower() == "nx.example":
            raise OSError("stub: name did not resolve")
        self.candidates = [(socket.AF_INET, ("127.0.0.1", port))]
        return self.candidates

    async def stub_outbound(self, candidates, port, timeout):
        self.outbound_calls += 1
        self.need(7, bool(self.resolve_calls) and candidates == self.candidates
                  and port == self.resolve_calls[-1][1],
                  "the connection was asked for %r, port %r — not what the resolver returned" % (candidates, port))
        if port == FUZZ_REFUSED_PORT:
            raise OSError("stub: connection refused")
        reader = asyncio.StreamReader()
        reader.feed_data(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")
        reader.feed_eof()
        self.origin = Writer(self, origin=True)
        return reader, self.origin

    def check_parse(self, line_bytes, ref):
        text = line_bytes.decode("latin-1")
        try:
            kind, host, port, path = parse_target(text)
        except Exception as exc:
            self.need(1, False, "parse_target raised %s on %s: %s"
                      % (exc.__class__.__name__, short(line_bytes), exc))
            return
        if kind is not None:
            self.need(1, ref is not None and kind == ref["kind"] and same_host(host, ref["host"])
                      and port == ref["port"] and path == ref["path"],
                      "parse_target serves %s as (%s, %r, %r, %r)" % (short(line_bytes), kind, host, port, path))
        else:
            self.need(1, ref is None, "parse_target refuses the well-formed request line %s: %r"
                      % (short(line_bytes), host))

    async def run(self, payload, chunks):
        expect = ref_split(payload, chunks)
        self.counts["cases"] = self.counts.get("cases", 0) + 1
        # 1. the parser: on the request line as the handler sees it, and on raw bytes
        where = expect[0] if expect[0] is not None else payload
        eol = REF_EOL.search(where)
        line_bytes = where[:eol.start()] if eol else where[:256]
        ref = ref_parse(line_bytes)
        self.check_parse(line_bytes, ref)
        self.check_parse(payload[:300], ref_parse(payload[:300]))
        # 2. the head
        try:
            got = await read_head(Feeder(chunks))
        except Exception as exc:
            self.need(2, False, "read_head raised %s: %s" % (exc.__class__.__name__, exc))
            got = (None, b"")
        self.need(2, got == expect, "read_head gave (%s, %s), want (%s, %s)"
                  % (short(got[0]), short(got[1]), short(expect[0]), short(expect[1])))
        # 3. the handler
        client = Writer(self)
        try:
            await asyncio.wait_for(self.proxy.handle(Feeder(chunks), client), 10)
        except FuzzFailure:
            raise
        except Exception as exc:
            self.need(3, False, "Proxy.handle raised %s: %s" % (exc.__class__.__name__, exc))
        log = self.log.getvalue()
        self.need(3, "internal error" not in log,
                  "Proxy.handle reached its last-resort handler: %r" % log.strip()[-120:])
        # 6. the log
        for line in log.split("\n"):
            self.need(6, not REF_CONTROL.search(line) and len(line) <= FUZZ_MAX_LOG_LINE,
                      "the log carries %s" % short(line.encode("latin-1")))
        # 7. nothing else was reached
        self.need(7, not self.connects and not self.resolver_hits,
                  "a connection was attempted to %s %s" % (self.connects[:3], self.resolver_hits[:3]))
        # 5. the resolver and the ALLOW line
        for host, port in self.resolve_calls:
            self.need(5, ref_allowed(host, port, self.entries) and allowed(host, port, self.entries),
                      "the resolver was asked for %r:%s, which the allowlist does not accept" % (host, port))
        allow_lines = [line for line in log.split("\n") if " ALLOW " in line]
        self.need(5, len(allow_lines) <= 1, "%d ALLOW lines for one connection" % len(allow_lines))
        if allow_lines:
            self.need(5, len(self.resolve_calls) == 1 and ref is not None
                      and same_host(self.resolve_calls[0][0], ref["host"])
                      and self.resolve_calls[0][1] == ref["port"]
                      and ref_allowed(ref["host"], ref["port"], self.entries),
                      "ALLOW was logged for %r, which the allowlist does not accept"
                      % (self.resolve_calls[:1] or log.strip()[-120:],))
        # 4. what the origin received
        received = self.origin.out if self.origin else b""
        self.need(4, bool(allow_lines) or received == b"",
                  "the origin received %s without an ALLOW" % short(received))
        if allow_lines and ref is not None:
            # the head, then everything the client sent after it: what read_head
            # had already read, and what the tunnel carried later
            tail = payload[len(expect[0]):]
            want = tail if ref["kind"] == "connect" else ref_relay(expect[0], ref, tail)
            self.need(4, received == want, "the origin received %s, want %s" % (short(received, 400), short(want, 400)))
            if ref["kind"] == "absolute":
                self.need(4, ref_request_fault(received) is None, ref_request_fault(received) or "")
        # 8. liveness: what should be served is served; every connection gets a decision
        self.need(8, any(" %s " % verdict in log for verdict in ("ALLOW", "DENY", "FAIL")),
                  "no decision was logged for %s" % short(payload))
        dead = ref is not None and (ref["host"].lower() in FUZZ_DEAD_NAMES or ref["port"] == FUZZ_REFUSED_PORT)
        if expect[0] is not None and ref is not None and ref_allowed(ref["host"], ref["port"], self.entries) \
                and not dead:
            self.need(8, bool(allow_lines), "a well-formed allowlisted request was not served: %s — %r"
                      % (short(line_bytes), log.strip()[-120:]))
        else:
            self.need(8, not allow_lines, "ALLOW was logged for %s" % short(line_bytes))
        self.need(8, not dead or received == b"", "the origin received %s from a refused name or port" % short(received))
        key = "ALLOW " + ref["kind"] if allow_lines and ref is not None else "no head" if expect[0] is None else "refused"
        self.counts[key] = self.counts.get(key, 0) + 1
        if self.resolve_calls:
            self.counts["resolved"] = self.counts.get("resolved", 0) + 1
        for verdict in ("DENY", "FAIL"):
            if " %s " % verdict in log:
                self.counts[verdict] = self.counts.get(verdict, 0) + 1


async def fuzz_run(seconds, seed, min_cases):
    """Cases until SECONDS have passed and min_cases were run, whichever is
    longer. One line on stdout; 0 when every case kept every invariant and the
    generator reached every path, else 1."""
    fuzz = Fuzzer(seed)
    saved = (resolve_public, open_outbound, socket.socket.connect, socket.socket.connect_ex, socket.getaddrinfo)

    def connect_tripwire(sock, address, *args):
        fuzz.connects.append(address)
        raise OSError("fuzz: tripwire")

    def getaddrinfo_tripwire(host, *args):
        fuzz.resolver_hits.append(host)
        raise socket.gaierror("fuzz: tripwire")

    def install():
        global resolve_public, open_outbound
        resolve_public, open_outbound = fuzz.stub_resolve, fuzz.stub_outbound
        socket.socket.connect = socket.socket.connect_ex = connect_tripwire
        socket.getaddrinfo = getaddrinfo_tripwire

    def restore():
        global resolve_public, open_outbound
        resolve_public, open_outbound = saved[0], saved[1]
        socket.socket.connect, socket.socket.connect_ex, socket.getaddrinfo = saved[2], saved[3], saved[4]

    install()
    try:
        started = time.monotonic()
        deadline, cases = started + seconds, 0
        while time.monotonic() < deadline or cases < min_cases:
            payload, chunks = fuzz.gen()
            cases += 1
            try:
                await fuzz.case(payload, chunks)
            except FuzzFailure as fail:
                print("ci-jobvm-egress: fuzz FAIL: invariant %d (%s): seed=%d case=%d: %s"
                      % (fail.number, INVARIANTS.get(fail.number, "the fuzz test itself"), seed, cases, fail.detail))
                print("  payload: %s" % short(payload, 600))
                print("  log: %r" % fail.log)
                return 1
        missing = [key for key in ("ALLOW connect", "ALLOW absolute", "no head", "refused", "DENY", "FAIL", "resolved")
                   if not fuzz.counts.get(key)]
        if missing:
            print("ci-jobvm-egress: fuzz FAIL: the generator never reached %s (seed=%d cases=%d)"
                  % (", ".join(missing), seed, cases))
            return 1
        counts = " ".join("%s=%d" % item for item in sorted(fuzz.counts.items()) if item[0] != "cases")
        print("ci-jobvm-egress: fuzz ok: seed=%d cases=%d secs=%.1f violations=0 | %s"
              % (seed, cases, time.monotonic() - started, counts))
        return 0
    finally:
        restore()


def main():
    ap = argparse.ArgumentParser(add_help=True, description=__doc__.split("\n\n", 1)[0])
    ap.add_argument("--listen", default="127.0.0.1:3128", help="host:port on the HOST side (default 127.0.0.1:3128)")
    ap.add_argument("--allow", help="allowlist file (required unless --self-test)")
    ap.add_argument("--log", help="append decisions here (default: stderr)")
    ap.add_argument("--connect-timeout", type=float, default=20.0)
    ap.add_argument("--self-test", action="store_true")
    ap.add_argument("--fuzz", type=float, metavar="SECONDS",
                    help="randomised test of the request path: at least SECONDS and --min-cases cases; no network")
    ap.add_argument("--seed", type=int, default=1, help="seed of --fuzz (cases are a pure function of it)")
    ap.add_argument("--min-cases", type=int, default=FUZZ_MIN_CASES, help="fewest --fuzz cases (default 200000)")
    args = ap.parse_args()
    if args.self_test:
        return self_test()
    if args.fuzz is not None:
        return asyncio.run(fuzz_run(args.fuzz, args.seed, args.min_cases))
    if not args.allow:
        ap.error("--allow FILE is required")
    entries = load_allowlist(args.allow)
    log_fh = open(args.log, "a", encoding="utf-8") if args.log else sys.stderr
    host, port = split_hostport(args.listen, default_port=None)
    if host is None:
        ap.error("--listen must be host:port")
    proxy = Proxy(entries, log_fh, args.connect_timeout)

    async def serve():
        server = await asyncio.start_server(proxy.handle, host, port)
        log_fh.write("ci-jobvm-egress: listening on %s:%d with %d allowlist entries\n" % (host, port, len(entries)))
        log_fh.flush()
        async with server:
            await server.serve_forever()

    try:
        asyncio.run(serve())
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
