#!/usr/bin/env python3
"""Run a private Xray SOCKS route for Fox's control plane and upstream dial.

The outbound comes from an existing V2Dex profile on this Mac. No VPS API is
used at runtime. The Fox core connects only to the loopback SOCKS listener.
"""

import json
import os
import pathlib
import plistlib
import re
import subprocess
import sys


LABEL = 'com.alireza.v2dex.fox-bootstrap'
ROOT = pathlib.Path.home() / 'Library/Application Support/V2Dex/Fox/bootstrap'
STATE = pathlib.Path.home() / 'Library/Preferences/com.alireza.v2dex.plist'
XRAY = pathlib.Path('/Applications/V2Dex.app/Contents/Resources/xray')
PORT = 19423


def private_write(path, value):
    temporary = path.with_suffix(path.suffix + '.tmp')
    fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        with os.fdopen(fd, 'w') as stream:
            json.dump(value, stream, separators=(',', ':'))
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, path)
    finally:
        temporary.unlink(missing_ok=True)


def selected_node(profile_id):
    persisted = plistlib.loads(STATE.read_bytes())['v2dex.persisted.app.state']
    profiles = json.loads(persisted)['profiles']
    profile = next((row for row in profiles if row.get('id') == profile_id), None)
    if not profile or len(profile.get('nodes') or []) != 1:
        raise ValueError('bootstrap profile is missing or ambiguous')
    node = profile['nodes'][0]
    if any(node.get(key) != value for key, value in
           (('protocol', 'vless'), ('transport', 'ws'), ('security', 'tls'))):
        raise ValueError('bootstrap profile is not VLESS WebSocket TLS')
    for key in ('server', 'port', 'uuid', 'sni', 'wsHost'):
        if not node.get(key):
            raise ValueError('bootstrap profile is incomplete')
    return node


def physical_interface():
    """Pick macOS's reachable IPv4 interface instead of a VPN/TUN device."""
    result = subprocess.run(['scutil', '--nwi'], capture_output=True,
                            text=True, timeout=10, check=True)
    for line in result.stdout.splitlines():
        match = re.match(r'^\s*([A-Za-z][A-Za-z0-9]*)\s*:\s*flags\s*:', line)
        if not match or 'IPv4' not in line:
            continue
        name = match.group(1)
        if name.startswith(('utun', 'tun', 'ppp', 'lo', 'awdl', 'llw')):
            continue
        return name
    raise RuntimeError('no physical IPv4 interface is reachable')


def xray_config(node, auth, interface):
    return {
        'log': {'loglevel': 'error'},
        'inbounds': [{
            'tag': 'fox-bootstrap-in', 'listen': '127.0.0.1', 'port': PORT,
            'protocol': 'socks', 'settings': {
                'auth': 'password', 'accounts': [
                    {'user': auth['username'], 'pass': auth['password']}],
                'udp': False,
            },
        }],
        'outbounds': [{
            'tag': 'fox-bootstrap-out', 'protocol': 'vless',
            'settings': {'vnext': [{
                'address': node['server'], 'port': int(node['port']),
                'users': [{'id': node['uuid'], 'encryption': 'none'}],
            }]},
            'streamSettings': {
                'network': 'ws', 'security': 'tls',
                'sockopt': {'interface': interface},
                'tlsSettings': {
                    'serverName': node['sni'],
                    'allowInsecure': node.get('allowInsecure', False),
                    'fingerprint': node.get('fingerprint') or 'chrome',
                },
                'wsSettings': {
                    'path': node.get('path') or '/',
                    'headers': {'Host': node['wsHost']},
                },
            },
        }, {'tag': 'block', 'protocol': 'blackhole'}],
        'routing': {'rules': [{
            'type': 'field', 'network': 'tcp,udp', 'outboundTag': 'fox-bootstrap-out',
        }]},
    }


def main():
    if os.geteuid() == 0:
        raise RuntimeError('Fox bootstrap must run as the signed-in user')
    if not XRAY.is_file():
        raise FileNotFoundError('V2Dex Xray binary is missing')
    auth = json.loads((ROOT / 'auth.json').read_text())
    if not auth.get('profileId') or not auth.get('username') or not auth.get('password'):
        raise ValueError('bootstrap settings are incomplete')
    node = selected_node(auth['profileId'])
    interface = physical_interface()
    config = ROOT / 'xray.json'
    private_write(config, xray_config(node, auth, interface))
    check = subprocess.run([str(XRAY), 'run', '-test', '-c', str(config)],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                           timeout=15)
    if check.returncode:
        raise RuntimeError('bootstrap Xray configuration is invalid')
    os.execv(str(XRAY), [str(XRAY), 'run', '-c', str(config)])


if __name__ == '__main__':
    try:
        main()
    except Exception as error:
        print(f'{LABEL}: {type(error).__name__}: {error}', file=sys.stderr)
        raise SystemExit(1)
