#!/usr/bin/python3
"""Install the V2Dex-only TUN launch daemon after one macOS admin approval."""

import argparse
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys

LABEL = 'com.alireza.v2dex.tunnel'
HELPER_DIR = Path('/Library/PrivilegedHelperTools')
DAEMON = HELPER_DIR / 'com.alireza.v2dex.tunnel_daemon.py'
BINARY = HELPER_DIR / 'com.alireza.v2dex.sing-box'
PLIST = Path('/Library/LaunchDaemons') / (LABEL + '.plist')


def install_file(source, destination, mode):
    temp = destination.with_name(destination.name + '.installing')
    with open(source, 'rb') as source_file, open(temp, 'wb') as output:
        shutil.copyfileobj(source_file, output)
    os.chown(temp, 0, 0)
    os.chmod(temp, mode)
    os.replace(temp, destination)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--user-uid', type=int, required=True)
    parser.add_argument('--temp-root', required=True)
    parser.add_argument('--daemon-source', required=True)
    parser.add_argument('--sing-box-source', required=True)
    args = parser.parse_args()
    if os.geteuid() != 0:
        raise PermissionError('Run after macOS administrator approval')
    # The login user is the only client allowed to control this helper.
    if args.user_uid <= 0 or Path(args.temp_root).stat().st_uid != args.user_uid:
        raise ValueError('The temporary directory does not belong to the login user')
    if Path(args.temp_root).stat().st_mode & 0o077:
        raise ValueError('The temporary directory must be private')
    if not Path(args.sing_box_source).is_file() or not Path(args.daemon_source).is_file():
        raise FileNotFoundError('V2Dex helper build inputs are missing')
    HELPER_DIR.mkdir(parents=True, exist_ok=True)
    install_file(args.daemon_source, DAEMON, 0o755)
    install_file(args.sing_box_source, BINARY, 0o755)
    settings = {
        'Label': LABEL,
        'ProgramArguments': ['/usr/bin/python3', str(DAEMON), '--uid', str(args.user_uid),
                             '--temp-root', str(Path(args.temp_root).resolve())],
        'RunAtLoad': True,
        'KeepAlive': True,
        'StandardOutPath': '/var/log/com.alireza.v2dex.tunnel.log',
        'StandardErrorPath': '/var/log/com.alireza.v2dex.tunnel.log',
    }
    staged_plist = PLIST.with_name(PLIST.name + '.installing')
    staged_plist.write_bytes(plistlib.dumps(settings))
    os.chown(staged_plist, 0, 0)
    os.chmod(staged_plist, 0o644)
    os.replace(staged_plist, PLIST)
    subprocess.run(['/bin/launchctl', 'bootout', 'system/' + LABEL],
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
    subprocess.run(['/bin/launchctl', 'bootstrap', 'system', str(PLIST)], check=True)
    subprocess.run(['/bin/launchctl', 'kickstart', '-k', 'system/' + LABEL], check=True)
    print('V2Dex TUN helper installed for user', args.user_uid)


if __name__ == '__main__':
    main()
