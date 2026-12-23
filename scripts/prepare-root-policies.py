#!/usr/bin/env python3
"""Decrypt the root window images of the selected IPSW build and sign them into the tree.

Runs before the kernel build so the storage archive is compiled with the real
owner policies (the same key, block tables and headers a device verifies on
boot). Outputs:

    TREE/build/verified-root-{OS,SystemOS,App}/{manifest.bin,hashes.bin,trusted-key.bin,verification.json}
    TREE/build/verified-root-<build>/{OS,SystemOS,App}/{manifest.header.bin,trusted-key.bin,verification.json}
    TREE/build/verified-root-host/keys/owner.pem  (kept with the tree; never committed)
"""
import argparse
import hashlib
import json
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.parse_args()
    sys.path.insert(0, str(ROOT / 'scripts'))
    from unixnu import cli
    from unixnu.config import Context
    from unixnu.ipsw import Ipsw
    from unixnu.util import sha256_file

    ctx = Context(cli.parser().parse_args(['build', 'userdata']))
    board = ctx.board
    windows = board.get('userdata', {}).get('windows') or []
    roots = board.get('root') or {}
    build = board.get('ipsw', {}).get('build')
    if not windows or not roots or not build:
        raise SystemExit('board.toml needs [userdata] windows, [root] digests and [ipsw] build')
    tree = ctx.tree
    if not (tree / 'build').is_dir():
        raise SystemExit(f'{tree} is not assembled: run "./unixnu tree" first')
    source = Ipsw(ctx)
    specs = []
    for window in windows:
        name, component = window['name'], window['component']
        image = source.disk_image(component)
        pin = roots.get(name.lower() + '_image_sha256')
        volume = roots.get(name.lower() + '_volume_uuid')
        if not pin or not volume:
            raise SystemExit(f'board.toml [root] has no digest or volume UUID for {name}')
        digest = sha256_file(image)
        if digest != pin.lower():
            raise SystemExit(f'{name}: raw image sha256 {digest} differs from the pinned {pin}')
        print(f'root image {name}: {image} ({image.stat().st_size} bytes) sha256 {digest}', flush=True)
        specs.append(f'{name}={image}:{volume}')
    output = tree / 'build' / f'verified-root-{build}'
    command = [sys.executable, str(ROOT / 'scripts/make-root-policies.py'),
               '--tree', str(tree), '--output', str(output)]
    for spec in specs:
        command += ['--window', spec]
    subprocess.run(command, check=True)
    anchor = None
    for window in windows:
        name = window['name']
        directory = output / name
        for entry in ('manifest.header.bin', 'trusted-key.bin', 'verification.json'):
            if not (directory / entry).is_file():
                raise SystemExit(f'{directory / entry}: missing after make-root-policies.py')
        record = json.loads((directory / 'verification.json').read_text())
        if record.get('real_c_signature_and_block_verification') is not True or record.get('original_image_modified') is not False:
            raise SystemExit(f'{name}: verification record is not a complete host verification')
        key = (directory / 'trusted-key.bin').read_bytes()
        if anchor is None:
            anchor = key
        elif key != anchor:
            raise SystemExit(f'{name}: windows were not signed by one owner key')
        print(f'root policy {name}: {record["blocks_verified"]} blocks verified, image {record["image_sha256"]}', flush=True)
    print(f'owner anchor sha256 {hashlib.sha256(anchor).hexdigest()}')


if __name__ == '__main__':
    main()
