#!/usr/bin/env python3
"""Check the retained updater wire contract independently of display branding."""
import argparse
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import re
import signal
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
# Independent acceptance values: do not derive these from the display product name.
CONTRACT = {'installedBundleFileName': 'GPT TouchBar HUD.app', 'executableName': 'GPTTouchBarHUD',
            'bundleIdentifier': 'io.github.zz-zed.GPTTouchBarHUD',
            'launchAgentLabel': 'io.github.zz-zed.GPTTouchBarHUD.CodexLauncher',
            'appSupportDirectoryName': 'GPT TouchBar HUD',
            'installerAssetPrefix': 'GPT-TouchBar-HUD', 'checksumFileName': 'SHA256SUMS.txt',
            'repository': 'zz-zed/GPT-TouchBar-hud'}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def check_source(root):
    identity = (root / 'Sources/AppIdentity.swift').read_text()
    release = (root / 'Sources/AppUpdateModels.swift').read_text()
    values = dict(re.findall(r'static let (\w+) = "([^"\n]*)"', identity + '\n' + release))
    for key, expected in CONTRACT.items():
        require(values.get(key) == expected, f'Updater compatibility contract changed: {key}')
    info = plistlib.loads((root / 'Resources/Info.plist').read_bytes())
    require(info['CFBundleName'] == info['CFBundleDisplayName'] == values['productName'], 'Display names disagree')
    require(info['CFBundleIdentifier'] == CONTRACT['bundleIdentifier'], 'Bundle identity changed')
    require(info['CFBundleExecutable'] == CONTRACT['executableName'], 'Executable identity changed')
    require('https://github.com/\\(repository)/releases/latest' in release
            and 'https://api.github.com/repos/\\(repository)/releases/latest' in release, 'Update entry points changed')
    # Shell scripts retain literal wire paths; no extra cross-language configuration is needed.
    require('GPT TouchBar HUD.app' in (root / 'scripts/build-app.sh').read_text(), 'Build app filename changed')
    require('"$STAGING_DIR/GPT TouchBar HUD.app"' in (root / 'scripts/package-dmg.sh').read_text(), 'DMG app filename changed')
    require('GPT-TouchBar-HUD-${VERSION}.dmg' in (root / 'scripts/package-dmg.sh').read_text(), 'DMG wire prefix changed')
    return {'displayName': values['productName'], 'version': info['CFBundleShortVersionString'],
            'build': str(info['CFBundleVersion']), 'contract': CONTRACT}


def load_script(filename):
    spec = importlib.util.spec_from_file_location(Path(filename).stem, ROOT / 'scripts' / filename)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def check_package(report, dmg, arch, checksums, *, check_mounted=None):
    expected_name = f"{CONTRACT['installerAssetPrefix']}-{report['version']}-{arch}.dmg"
    require(dmg.name == expected_name, 'DMG asset filename changed')
    digest = hashlib.sha256(dmg.read_bytes()).hexdigest()
    require(checksums.read_text() == f'{digest}  {expected_name}\n', 'Checksum file does not bind this exact asset')
    verifier = load_script('verify-public-release.py')
    report['package'] = verifier.verify_dmg(dmg, arch, report['version'], report['build'],
                                            product_name=report['displayName'], check_mounted=check_mounted)
    require(report['package']['executable'] == CONTRACT['executableName'], 'Package executable changed')
    report['sha256'] = digest


def write_report(report, output):
    if output is not None:
        output.parent.mkdir(parents=True, exist_ok=True)
        output.write_text(json.dumps(report, indent=2) + '\n')
    print('PASS: retained update names, identity, repository, display consistency'
          + (' and real DMG/checksums' if 'package' in report else ''), flush=True)


def terminate(signum, _frame):
    raise SystemExit(128 + signum)


def verify_package(report, dmg, arch, checksums, output):
    from private_work import external_output_path

    output = external_output_path(output, root=ROOT)
    require(output.is_dir() and not any(output.iterdir()), 'Package verification requires an empty evidence directory')
    legacy = load_script('test-legacy-update-compatibility.py')
    legacy.require_native(arch)

    def check_mounted(mount):
        env = dict(os.environ, HUD_APP_DIR=str(mount / CONTRACT['installedBundleFileName']), HUD_BUILD_ARCHS=arch)
        subprocess.run([sys.executable, 'scripts/verify_app.py', '--volume-layout', str(mount)], cwd=ROOT, check=True)
        subprocess.run(['bash', 'scripts/verify-app.sh'], cwd=ROOT, env=env, check=True)
        subprocess.run(['bash', 'scripts/test-first-open.sh'], cwd=ROOT, env=env, check=True)
        require(legacy.inspect_mounted_dmg(dmg, arch, mount) == report['version'], 'Historical updater target version changed')

    check_package(report, dmg, arch, checksums, check_mounted=check_mounted)
    write_report(report, output / 'contract.json')
    subprocess.run([sys.executable, 'scripts/test-earliest-update-contract.py', '--version', report['version'],
                    '--arch', arch, '--checksums', str(checksums), '--output', str(output / 'earliest')],
                   cwd=ROOT, check=True)
    legacy_output = output / 'legacy'
    legacy_output.mkdir()
    result = legacy._run_update_cases(dmg, arch, legacy_output, report['version'])
    require(result['dmgSHA256'] == report['sha256'], 'DMG digest changed during historical updater tests')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--source', type=Path, default=ROOT)
    parser.add_argument('--dmg', type=Path)
    parser.add_argument('--arch', choices=('arm64', 'x86_64'))
    parser.add_argument('--checksums', type=Path)
    parser.add_argument('--output', type=Path)
    parser.add_argument('--verify-package', action='store_true', help='Run the complete local package verification')
    args = parser.parse_args()
    report = check_source(args.source)
    if args.verify_package:
        require(args.dmg and args.arch and args.checksums and args.output,
                'Package verification requires --dmg, --arch, --checksums and --output')
        signal.signal(signal.SIGTERM, terminate)
        verify_package(report, args.dmg.resolve(strict=True), args.arch, args.checksums.resolve(strict=True), args.output)
    else:
        if args.dmg:
            require(args.arch is not None and args.checksums is not None, 'DMG checks need --arch and --checksums')
            check_package(report, args.dmg, args.arch, args.checksums)
        write_report(report, args.output)


if __name__ == '__main__':
    main()
