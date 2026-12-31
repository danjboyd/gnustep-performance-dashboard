#!/usr/bin/env python3
"""Read-only hosted release/feed checks against an explicitly reviewed inventory."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import struct
import subprocess
import sys
import urllib.request

ROOT = Path(__file__).resolve().parents[2]


def require(value, message):
    if not value:
        raise ValueError(message)


def sha(path):
    with Path(path).open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


ARCHES = ('x86_64', 'aarch64')
DEFAULT_FEED = 'https://danjboyd.github.io/gnustep-performance-dashboard/updates/linux/stable.json'


def filenames(version, arch='x86_64'):
    require(re.fullmatch(r'\d+\.\d+\.\d+', version), 'Stable numeric version required')
    require(arch in ('x86_64', 'aarch64'), 'Unsupported Linux architecture')
    stem = f'PerformanceDashboard-{version}'
    feed = stem + f'-{arch}.update-feed.json'
    return {stem + '-sources.tar.gz', stem + f'-{arch}.AppImage',
            stem + f'-{arch}.AppImage.zsync', stem + f'-{arch}.provenance.json',
            feed, 'SHA256SUMS', 'assembly.json'}, feed


def architectures(values):
    values = [values] if isinstance(values, str) else list(values)
    require(values and len(set(values)) == len(values)
            and all(arch in ARCHES for arch in values), 'Unsupported or duplicate Linux architecture')
    return [arch for arch in ARCHES if arch in values]


def selection(version, arches):
    names, feeds = set(), {}
    for arch in architectures(arches):
        selected, feed = filenames(version, arch)
        names.update(selected)
        feeds[arch] = feed
    return names, feeds


def icon_names(version, arches):
    return {f'PerformanceDashboard-{version}-{arch}.icon.png' for arch in arches}


def inventory(path, version, arches='x86_64'):
    record = json.loads(Path(path).read_text())
    names, feeds = selection(version, arches)
    # Each architecture also publishes the app icon that its feed
    # links (package.icon); older reviewed inventories have none.
    icons = icon_names(version, feeds)
    require(set(record['files']) == set(record['sizes']) and set(record['files']) in (names, names | icons),
            'Reviewed inventory must contain exactly the version-derived names for every selected architecture')
    require(all(re.fullmatch('[0-9a-f]{64}', h) for h in record['files'].values()), 'Invalid reviewed hash')
    require(all(type(n) is int and n > 0 for n in record['sizes'].values()), 'Invalid reviewed size')
    return record, feeds


def architecture_fields(arches):
    arches = architectures(arches)
    return {'arch': arches[0]} if len(arches) == 1 else {'arches': arches}


def feed_urls(args):
    arches = architectures(args.arch)
    values = args.feed_url or []
    if isinstance(values, str):
        values = [values]
    if not values and arches == ['x86_64']:
        return {'x86_64': DEFAULT_FEED}
    if len(values) == 1 and len(arches) == 1 and re.match(r'https?://', values[0]):
        urls = {arches[0]: values[0]}
    else:
        urls = {}
        for value in values:
            arch, separator, url = value.partition('=')
            require(separator and arch in arches and arch not in urls,
                    'Specify one --feed-url ARCH=URL per selected architecture')
            urls[arch] = url
    require(set(urls) == set(arches) and len(set(urls.values())) == len(arches),
            'Distinct explicit feed URLs required for every selected architecture')
    require(all(re.match(r'https?://[^/]+', url) for url in urls.values()), 'HTTP(S) feed URL required')
    return urls


def api(endpoint):
    return json.loads(subprocess.check_output(['gh', 'api', endpoint], text=True))


def signature(feed, directory, anchor):
    public = json.loads(Path(anchor).read_text())['publicEDKey']
    # Public anchor only; never inherit private signing credentials.
    env = {'PATH': os.defpath, 'UPDATE_ED_PUBLIC_KEY': public}
    subprocess.run([sys.executable, str(ROOT / 'scripts/sign-update-feed.py'),
                    '--verify', str(feed), str(directory)], env=env, check=True)


def feed_binding(contents, record, version, arch, legacy_x86=False, directory=None):
    assets = contents['releases'][0].get('assets', [])
    require(len(assets) == 1, 'Feed must contain exactly one architecture payload')
    asset = assets[0]
    platform = {'x86_64': 'linux-x64', 'aarch64': 'linux-arm64'}[arch]
    require(asset.get('backend') == 'appimage' and asset.get('platform') == platform,
            'Feed backend/platform differs from selected architecture: ' + arch)
    architecture = contents.get('architecture')
    require(architecture == arch or (architecture is None and legacy_x86),
            'Feed architecture differs: ' + arch)
    require(asset.get('architecture', arch) == arch, 'Feed asset architecture differs: ' + arch)
    image = f'PerformanceDashboard-{version}-{arch}.AppImage'
    for payload, expected in ((asset, image), (asset.get('zsync', {}), image + '.zsync')):
        require(payload.get('name') == expected, 'Feed payload name differs: ' + arch)
        require(payload.get('sha256') == record['files'][expected]
                and payload.get('sizeBytes') == record['sizes'][expected],
                'Feed payload hash/size differs: ' + expected)
    icon_binding(contents, record, version, arch, asset.get('url', ''), directory)
    return architecture is None


def icon_binding(contents, record, version, arch, asset_url, directory=None):
    """package.icon must name the reviewed icon asset beside the AppImage, or be absent with it."""
    name = f'PerformanceDashboard-{version}-{arch}.icon.png'
    icon = contents.get('package', {}).get('icon')
    if name not in record['files']:
        require(icon is None, 'Feed package.icon names an unreviewed asset: ' + arch)
        return
    require(isinstance(icon, dict) and icon.get('name') == name and icon.get('sha256') == record['files'][name],
            'Feed package.icon differs from the reviewed icon asset: ' + arch)
    require(isinstance(asset_url, str) and '/' in asset_url
            and icon.get('url') == asset_url.rsplit('/', 1)[0] + '/' + name,
            'Feed package.icon URL is not the release asset beside the AppImage: ' + arch)
    if directory is not None:
        with (Path(directory) / name).open('rb') as stream:
            head = stream.read(24)
        require(len(head) == 24 and head[:8] == b'\x89PNG\r\n\x1a\n' and head[12:16] == b'IHDR'
                and [icon.get('width'), icon.get('height')] == list(struct.unpack('>II', head[16:24])),
                'Feed package.icon size differs from the PNG: ' + arch)


def local_assets(directory, record, version, anchor, arches='x86_64'):
    _, feeds = selection(version, arches)
    directory = Path(directory)
    require({p.name for p in directory.iterdir()} == set(record['files']), 'Unexpected/missing downloaded files')
    for name, digest in record['files'].items():
        path = directory / name
        require(path.is_file() and not path.is_symlink(), 'Asset must be a regular file: ' + name)
        require(path.stat().st_size == record['sizes'][name] and sha(path) == digest, 'Asset bytes differ: ' + name)
    sums = (directory / 'SHA256SUMS').read_text().splitlines()
    expected = {name: h for name, h in record['files'].items() if name != 'SHA256SUMS'}
    parsed = {}
    for line in sums:
        match = re.fullmatch(r'([0-9a-f]{64})  (.+)', line)
        require(match and match[2] not in parsed, 'Malformed or duplicate SHA256SUMS entry')
        parsed[match[2]] = match[1]
    require(parsed == expected, 'SHA256SUMS differs from reviewed inventory')
    notices = []
    for arch, feed in feeds.items():
        contents = json.loads((directory / feed).read_text())
        require(contents['package']['version'] == version and contents['channel'] == 'stable'
                and len(contents['releases']) == 1 and contents['releases'][0]['version'] == version
                and contents['releases'][0]['tag'] == 'v' + version, 'Feed release version/channel differs')
        if feed_binding(contents, record, version, arch,
                        legacy_x86=len(feeds) == 1 and arch == 'x86_64', directory=directory):
            notices.append('Legacy single-x86 feed: architecture bound by linux-x64 and exact payload names.')
        signature(directory / feed, directory, anchor)
    return notices


def assets(args, record, feeds):
    tag = 'v' + args.version
    release = api(f'repos/{args.repo}/releases/tags/{tag}')
    latest = api(f'repos/{args.repo}/releases/latest')
    require(release['tag_name'] == tag and release['name'] == 'Performance Dashboard ' + tag, 'Release identity differs')
    require(not release['draft'] and not release['prerelease'] and latest['id'] == release['id'], 'Release is not stable Latest')
    require(len(release['assets']) == len(record['files']) and {a['name']: a['size'] for a in release['assets']} == record['sizes'], 'Hosted asset inventory differs')
    require(sha(args.notes) == args.notes_sha256, 'Reviewed notes hash differs')
    require(release['body'].encode() == args.notes.read_bytes(), 'Hosted body bytes differ')
    args.evidence.mkdir(parents=True, exist_ok=False)
    dest = args.evidence / 'assets'
    command = ['gh', 'release', 'download', tag, '--repo', args.repo, '--dir', str(dest)]
    for name in sorted(record['files']):
        command.extend(['--pattern', name])
    subprocess.run(command, check=True)  # No clobber; one download, no retry.
    notices = local_assets(dest, record, args.version, args.anchor, args.arch)
    result = dict(status='PASS', version=args.version, **architecture_fields(args.arch), repo=args.repo,
                  releaseURL=release['html_url'], files=record['files'], sizes=record['sizes'],
                  notesSHA256=args.notes_sha256, notices=notices)
    if notices:
        (args.evidence / 'notices.txt').write_text('\n'.join(notices) + '\n')
    (args.evidence / 'assets-PASS.json').write_text(json.dumps(result, indent=2) + '\n')
    return result


def live_feed(args, record, feeds):
    saved = json.loads((args.evidence / 'assets-PASS.json').read_text())
    require(saved['status'] == 'PASS' and saved['version'] == args.version and saved['repo'] == args.repo
            and architectures(saved.get('arches', saved.get('arch', 'x86_64'))) == architectures(args.arch)
            and saved['files'] == record['files'] and saved['sizes'] == record['sizes']
            and saved['notesSHA256'] == args.notes_sha256, 'Matching hosted asset PASS required first')
    require(sha(args.notes) == args.notes_sha256, 'Reviewed notes hash differs')
    # Recheck retained bytes/signatures so a stale PASS cannot mask local changes.
    notices = local_assets(args.evidence / 'assets', record, args.version, args.anchor, args.arch)
    require(not (args.evidence / 'feed-PASS.json').exists(), 'Feed already verified; use explicit new evidence')
    urls = feed_urls(args)
    results = {}
    for arch, feed in feeds.items():
        request = urllib.request.Request(urls[arch], headers={'Cache-Control': 'no-cache'})
        with urllib.request.urlopen(request, timeout=30) as response:
            data = response.read(1024 * 1024 + 1)
        require(len(data) <= 1024 * 1024 and hashlib.sha256(data).hexdigest() == record['files'][feed], 'Live feed bytes differ: ' + arch)
        live = args.evidence / ('live-stable.json' if len(feeds) == 1 else 'live-stable-' + arch + '.json')
        with live.open('xb') as stream:
            stream.write(data)
        signature(live, args.evidence / 'assets', args.anchor)
        results[arch] = dict(url=urls[arch], SHA256=record['files'][feed])
    result = dict(status='PASS', version=args.version, **architecture_fields(args.arch), notices=notices)
    if len(feeds) == 1:
        result.update(next(iter(results.values())))
    else:
        result['feeds'] = results
    (args.evidence / 'feed-PASS.json').write_text(json.dumps(result, indent=2) + '\n')
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('phase', choices=['assets', 'feed'])
    parser.add_argument('--version', required=True)
    parser.add_argument('--arch', choices=ARCHES, action='append', help='Repeat for a combined inventory; default x86_64')
    parser.add_argument('--record', required=True, type=Path, help='Reviewed files/sizes JSON')
    parser.add_argument('--notes', required=True, type=Path)
    parser.add_argument('--notes-sha256', required=True)
    parser.add_argument('--anchor', required=True, type=Path, help='Reviewed publicEDKey JSON')
    parser.add_argument('--evidence', required=True, type=Path, help='Fresh directory for assets; same directory for feed')
    parser.add_argument('--repo', default='danjboyd/gnustep-performance-dashboard')
    parser.add_argument('--feed-url', action='append', help='ARCH=URL per arch; a bare URL is accepted for one arch')
    args = parser.parse_args()
    try:
        args.arch = architectures(args.arch or ['x86_64'])
        record, feeds = inventory(args.record, args.version, args.arch)
        require(re.fullmatch('[0-9a-f]{64}', args.notes_sha256), 'Invalid notes SHA256')
        result = assets(args, record, feeds) if args.phase == 'assets' else live_feed(args, record, feeds)
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as error:
        parser.exit(1, str(error) + '\n')
    print(json.dumps(result, sort_keys=True))


if __name__ == '__main__':
    main()
