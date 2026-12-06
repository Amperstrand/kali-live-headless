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

  --allow FILE   one entry per line, `suffix` or `suffix:port`, `#` comments.
                 A destination matches when its host name equals the suffix or
                 ends with `.` + suffix, and the port matches (any of the
                 default ports 80/443 when the entry has none). An entry with
                 a `*` is a glob matched against the whole host name instead
                 (for an account family that must not become a whole domain).
  --log FILE     append one line per decision (default: stderr)
  --self-test    check the allowlist logic and the protocol handling without
                 any network.

Exit codes: 0 ok; 1 failure; 2 usage.
"""
import argparse
import asyncio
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


def parse_target(line):
    """Parse a request line.

    Returns (kind, host, port, rest) with kind in {"connect", "absolute"} for a
    request the proxy can serve, or (None, reason, None, None).
    """
    parts = line.split()
    if len(parts) != 3:
        return None, "malformed request line", None, None
    method, target, _version = parts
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
    (independent review, 2026-12-05).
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


def printable(text):
    """A log field must not carry control characters (a request line can)."""
    return "".join(c if 32 <= ord(c) < 127 else "?" for c in str(text))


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
            line = head.split(b"\r\n", 1)[0].split(b"\n", 1)[0].decode("latin-1")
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
                # origin-form request line with the path from the absolute URI
                method = line.split()[0]
                rest = head.split(b"\r\n", 1)[1] if b"\r\n" in head else head.split(b"\n", 1)[1]
                swriter.write(method.encode("latin-1") + b" " + path.encode("latin-1") + b" HTTP/1.1\r\n"
                              + strip_proxy_headers(rest) + extra)
                await swriter.drain()
            await asyncio.gather(pipe(creader, swriter), pipe(sreader, cwriter))
        except (ConnectionError, TimeoutError, OSError):
            pass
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
          "the log carries no control characters; a bad host is never resolved")
    for line in ("GET /index.html HTTP/1.1", "GET https://github.com/ HTTP/1.1", "CONNECT bad:x HTTP/1.1",
                 "CONNECT [::1]:99999 HTTP/1.1", "GARBAGE", "CONNECT a:1 b c HTTP/1.1"):
        if parse_target(line)[0] is not None:
            raise SystemExit(f"ci-jobvm-egress: self-test: {line!r} must be refused")
    print("ci-jobvm-egress: self-test ok (%d allowlist cases, %d request lines)" % (len(cases), len(checks) + 6))
    return 0


def main():
    ap = argparse.ArgumentParser(add_help=True, description=__doc__.split("\n\n", 1)[0])
    ap.add_argument("--listen", default="127.0.0.1:3128", help="host:port on the HOST side (default 127.0.0.1:3128)")
    ap.add_argument("--allow", help="allowlist file (required unless --self-test)")
    ap.add_argument("--log", help="append decisions here (default: stderr)")
    ap.add_argument("--connect-timeout", type=float, default=20.0)
    ap.add_argument("--self-test", action="store_true")
    args = ap.parse_args()
    if args.self_test:
        return self_test()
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
