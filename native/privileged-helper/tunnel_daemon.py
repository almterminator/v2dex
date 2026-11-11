#!/usr/bin/python3
"""Root-owned, single-user V2Dex TUN launcher.

The app can request start/stop over a user-owned local socket. This daemon
constructs the sing-box config itself; it never executes a user-supplied
command or passes an arbitrary user config to a root process.
"""

import argparse
import copy
import ctypes
import ipaddress
import json
import os
from pathlib import Path
import re
import signal
import socket
import subprocess
import sys
import time

SOCKET = Path('/var/run/com.alireza.v2dex.tunnel.sock')
CONFIG = Path('/var/run/com.alireza.v2dex.tunnel.json')
PIDFILE = Path('/var/run/com.alireza.v2dex.tunnel.pid')
BINARY = Path('/Library/PrivilegedHelperTools/com.alireza.v2dex.sing-box')
MAX_MESSAGE = 8192


def peer_uid(connection):
    uid = ctypes.c_uint()
    gid = ctypes.c_uint()
    libc = ctypes.CDLL('/usr/lib/libSystem.B.dylib', use_errno=True)
    if libc.getpeereid(connection.fileno(), ctypes.byref(uid), ctypes.byref(gid)) != 0:
        raise OSError(ctypes.get_errno(), 'getpeereid failed')
    return uid.value


def read_private_file(path, prefix, uid):
    candidate = Path(path)
    if not candidate.name.startswith(prefix) or not candidate.name.endswith(('.json', '.log')):
        raise ValueError('invalid V2Dex runtime filename')
    fd = os.open(candidate, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        stat = os.fstat(fd)
        if stat.st_uid != uid or not (stat.st_mode & 0o170000) == 0o100000:
            raise ValueError('runtime file is not owned by the signed-in user')
        if stat.st_size > 1024 * 1024:
            raise ValueError('runtime file is too large')
        return os.read(fd, 1024 * 1024 + 1)
    finally:
        os.close(fd)


def endpoint_exclusions(raw):
    if not isinstance(raw, list) or len(raw) > 128:
        raise ValueError('too many route exclusions')
    result = []
    for value in raw:
        network = ipaddress.ip_network(value, strict=True)
        if network.prefixlen != network.max_prefixlen or network.is_unspecified:
            raise ValueError('only exact host exclusions are allowed')
        result.append(str(network))
    return sorted(set(result))


def trusted_tun_config(source):
    """Extract only safe addresses from V2Dex's generated TUN config."""
    inbounds = source.get('inbounds')
    outbounds = source.get('outbounds')
    if not isinstance(inbounds, list) or len(inbounds) != 1 or not isinstance(outbounds, list):
        raise ValueError('unexpected TUN config structure')
    inbound = inbounds[0]
    proxy = next((x for x in outbounds if x.get('tag') == 'proxy'), None)
    if inbound.get('type') != 'tun' or inbound.get('tag') != 'tun-in':
        raise ValueError('unexpected TUN inbound')
    if not proxy or proxy.get('type') != 'socks' or proxy.get('server') != '127.0.0.1' or proxy.get('server_port') != 2092:
        raise ValueError('unexpected TUN proxy')
    routes = inbound.get('route_address') or []
    if not {'0.0.0.0/1', '128.0.0.0/1'}.issubset(set(routes)):
        raise ValueError('full IPv4 routes are required')
    extra_dns = []
    for value in routes:
        if value in ('0.0.0.0/1', '128.0.0.0/1', '::/1', '8000::/1'):
            continue
        network = ipaddress.ip_network(value, strict=True)
        if network.version != 4 or network.prefixlen != 32 or not network.is_private:
            raise ValueError('unexpected route address')
        extra_dns.append(str(network))
    exclusions = endpoint_exclusions(inbound.get('route_exclude_address') or [])
    route_address = ['0.0.0.0/1', '128.0.0.0/1', *extra_dns]
    if '::/1' in routes and '8000::/1' in routes:
        route_address += ['::/1', '8000::/1']
    rules = []
    if exclusions:
        rules.append({'ip_cidr': exclusions, 'action': 'route', 'outbound': 'direct'})
    # The ordinary Configs tab may use a domain, rather than an IP, as its
    # Xray endpoint. Preserve that single direct route to avoid a TUN loop.
    source_route = source.get('route') or {}
    for rule in source_route.get('rules') or []:
        if rule.get('action') != 'route' or rule.get('outbound') != 'direct':
            continue
        domains = rule.get('domain')
        if domains is None:
            continue
        if not isinstance(domains, list) or len(domains) != 1 or not isinstance(domains[0], str):
            raise ValueError('unexpected direct domain rule')
        domain = domains[0]
        if len(domain) > 253 or not re.fullmatch(r'[A-Za-z0-9.-]+', domain) or '..' in domain:
            raise ValueError('invalid direct endpoint domain')
        rules.append({'domain': [domain], 'action': 'route', 'outbound': 'direct'})
    rules += [
        {'protocol': 'dns', 'action': 'hijack-dns'},
        {'network': 'udp', 'port': 443, 'action': 'reject'},
        {'process_name': ['xray', 'firefox-vpn-core'], 'action': 'route', 'outbound': 'direct'},
        {'ip_is_private': True, 'action': 'route', 'outbound': 'direct'},
    ]
    addresses = inbound.get('address') or []
    allowed_addresses = ['172.19.0.1/30', 'fdfe:dcba:9876::1/126']
    if addresses not in (allowed_addresses[:1], allowed_addresses):
        raise ValueError('unexpected TUN address')
    return {
        'log': {'level': 'warn'},
        'dns': {'servers': [{
            'tag': 'remote', 'type': 'https', 'server': '1.1.1.1',
            'server_port': 443, 'path': '/dns-query',
            'tls': {'enabled': True, 'server_name': 'cloudflare-dns.com'},
            'detour': 'proxy',
        }], 'final': 'remote', 'strategy': 'ipv4_only'},
        'inbounds': [{
            'type': 'tun', 'tag': 'tun-in',
            'address': addresses,
            'auto_route': True, 'strict_route': True, 'stack': 'system',
            'route_address': route_address, 'route_exclude_address': exclusions,
        }],
        'outbounds': [
            {'tag': 'proxy', 'type': 'socks', 'server': '127.0.0.1', 'server_port': 2092, 'version': '5'},
            {'tag': 'direct', 'type': 'direct', 'domain_resolver': {'server': 'remote', 'strategy': 'ipv4_only'}},
        ],
        'route': {'auto_detect_interface': True,
                  'default_domain_resolver': {'server': 'remote', 'strategy': 'ipv4_only'},
                  'final': 'proxy', 'rules': rules},
    }


class Daemon:
    def __init__(self, uid, temp_root):
        self.uid = uid
        self.temp_root = Path(temp_root).resolve(strict=True)
        parent = self.temp_root.stat()
        if parent.st_uid != uid or parent.st_mode & 0o077:
            raise PermissionError('private temporary directory is required')
        self.child = None
        self.server = None
        self.stopping = False

    def allowed(self, path, prefix, *, new_log=False):
        candidate = Path(path)
        expected_parent = self.temp_root if new_log else self.temp_root / 'v2dex-runtime'
        if candidate.parent.resolve(strict=True) != expected_parent:
            raise ValueError('runtime file is outside the V2Dex directory')
        suffix = 'log' if new_log else 'json'
        if not re.fullmatch(re.escape(prefix) + r'[A-Fa-f0-9-]{36}\.' + suffix, candidate.name):
            raise ValueError('unexpected runtime filename')
        if new_log:
            return candidate
        return read_private_file(candidate, prefix, self.uid)

    def start(self, command):
        config_bytes = self.allowed(command.get('config_path', ''), 'sing-box-')
        log = self.allowed(command.get('log_path', ''), 'v2dex-sing-box-', new_log=True)
        source = json.loads(config_bytes)
        trusted = trusted_tun_config(source)
        with open(CONFIG, 'w') as output:
            os.chmod(CONFIG, 0o600)
            json.dump(trusted, output, separators=(',', ':'))
        check = subprocess.run([str(BINARY), 'check', '-c', str(CONFIG)],
                               capture_output=True, text=True, timeout=15)
        if check.returncode:
            raise RuntimeError('trusted TUN config failed validation: ' + check.stderr[-300:])
        self.stop()
        log_fd = os.open(log, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
        with os.fdopen(log_fd, 'w') as output:
            os.fchown(output.fileno(), self.uid, -1)
            self.child = subprocess.Popen([str(BINARY), 'run', '-c', str(CONFIG)],
                                          stdin=subprocess.DEVNULL, stdout=output,
                                          stderr=subprocess.STDOUT, start_new_session=True)
            PIDFILE.write_text(str(self.child.pid))
            os.chmod(PIDFILE, 0o600)
        time.sleep(0.5)
        if self.child.poll() is not None:
            raise RuntimeError('sing-box exited during startup')
        return {'pid': self.child.pid}

    def stop(self, expected_pid=None):
        if self.child is None:
            return {'stopped': True}
        if expected_pid is not None and int(expected_pid) != self.child.pid:
            raise ValueError('TUN process is not owned by this helper')
        if self.child.poll() is None:
            self.child.terminate()
            try:
                self.child.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.child.kill()
                self.child.wait(timeout=5)
        self.child = None
        PIDFILE.unlink(missing_ok=True)
        return {'stopped': True}

    def cleanup_orphan(self):
        if not PIDFILE.exists():
            return
        try:
            pid = int(PIDFILE.read_text())
            ps = subprocess.run(['/bin/ps', '-p', str(pid), '-o', 'command='],
                                capture_output=True, text=True, timeout=3)
            if ps.returncode == 0 and ps.stdout.strip() == f'{BINARY} run -c {CONFIG}':
                os.kill(pid, signal.SIGTERM)
        except (ValueError, ProcessLookupError, OSError, subprocess.TimeoutExpired):
            pass
        PIDFILE.unlink(missing_ok=True)

    def request(self, connection):
        if peer_uid(connection) != self.uid:
            raise PermissionError('wrong local user')
        connection.settimeout(4)
        raw = bytearray()
        while b'\n' not in raw and len(raw) < MAX_MESSAGE:
            part = connection.recv(4096)
            if not part:
                break
            raw.extend(part)
        if len(raw) >= MAX_MESSAGE or b'\n' not in raw:
            raise ValueError('invalid request size')
        command = json.loads(raw.split(b'\n', 1)[0])
        action = command.get('action')
        if action == 'start': return self.start(command)
        if action == 'stop': return self.stop(command.get('pid'))
        if action == 'status': return {'pid': self.child.pid if self.child and self.child.poll() is None else None}
        raise ValueError('unknown action')

    def run(self):
        if os.geteuid() != 0:
            raise PermissionError('V2Dex TUN helper must run as root')
        if not BINARY.is_file() or BINARY.stat().st_uid != 0:
            raise PermissionError('root-owned sing-box binary is missing')
        self.cleanup_orphan()
        SOCKET.unlink(missing_ok=True)
        server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.server = server
        server.bind(str(SOCKET))
        os.chown(SOCKET, self.uid, -1)
        os.chmod(SOCKET, 0o600)
        server.listen(4)
        server.settimeout(1)
        while not self.stopping:
            try:
                connection, _ = server.accept()
            except socket.timeout:
                continue
            with connection:
                try:
                    response = {'ok': True, **self.request(connection)}
                except Exception as error:
                    response = {'ok': False, 'error': f'{type(error).__name__}: {error}'}
                connection.sendall(json.dumps(response).encode() + b'\n')
        self.stop()
        server.close()
        SOCKET.unlink(missing_ok=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--uid', type=int, required=True)
    parser.add_argument('--temp-root', required=True)
    args = parser.parse_args()
    daemon = Daemon(args.uid, args.temp_root)
    def shutdown(_signal, _frame): daemon.stopping = True
    signal.signal(signal.SIGTERM, shutdown)
    signal.signal(signal.SIGINT, shutdown)
    daemon.run()


if __name__ == '__main__':
    main()
