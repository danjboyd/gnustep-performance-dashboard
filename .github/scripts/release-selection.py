#!/usr/bin/env python3
"""Select an unsigned release producer from committed inputs, never a secret."""
import argparse
import json
from pathlib import Path
import re


def select(manifest, production, ref, override=''):
    config = json.loads(Path(production).read_text())
    if config.get('schemaVersion') != 1 or config.get('linuxProducer') not in ('managed', 'custom-csd'):
        raise ValueError('Explicit managed/custom-csd release producer required')
    base = json.loads(Path(manifest).read_text())['package']['version']
    if ref.startswith('refs/heads/release/') and ref != 'refs/heads/release/v' + base:
        raise ValueError('Release branch must be release/v' + base + ' (package.version), not ' + ref[len('refs/heads/'):])
    version = ref[len('refs/tags/v'):] if ref.startswith('refs/tags/v') else override or base
    if not re.fullmatch(r'\d+\.\d+\.\d+(?:-[A-Za-z0-9.-]+)?', version) or version.split('-', 1)[0] != base:
        raise ValueError('Release version must match package.version')
    return {'version': version, 'producer': config['linuxProducer']}


def custom_version(manifest, production, mode, version):
    selected = select(manifest, production, '', version)
    if selected['producer'] != 'custom-csd':
        raise ValueError('Custom producer must be selected explicitly')
    base = json.loads(Path(manifest).read_text())['package']['version']
    valid = version == base if mode == 'production' else bool(
        re.fullmatch(re.escape(base) + r'-review(?:\.[0-9]+)?', version)) if mode == 'review' else False
    if not valid:
        raise ValueError('Custom production requires exact package.version; review requires -review suffix')
    return selected


def review_inputs(manifest, selected):
    if selected['producer'] != 'custom-csd':
        raise ValueError('Custom review inputs require the custom-csd producer')
    base = selected['version'].split('-', 1)[0]
    path = Path(manifest).parent / 'linux' / ('v' + base.replace('.', '') + '-review-inputs.json')
    if not path.is_file():
        raise ValueError('Missing review-inputs manifest for release ' + base + ': ' + str(path))
    return path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--manifest', default='packaging/package.manifest.json')
    parser.add_argument('--production', default='packaging/linux/release-production.json')
    parser.add_argument('--ref', default='')
    parser.add_argument('--custom-mode')
    parser.add_argument('--version', default='')
    parser.add_argument('--review-inputs', action='store_true',
                        help='Print the selected version\'s required custom review manifest path')
    args = parser.parse_args()
    try:
        result = custom_version(args.manifest, args.production, args.custom_mode, args.version) if args.custom_mode else select(
            args.manifest, args.production, args.ref, args.version)
        if args.review_inputs:
            print(review_inputs(args.manifest, result))
            return
    except (OSError, ValueError, KeyError, TypeError) as error:
        parser.exit(1, str(error) + '\n')
    for name, value in result.items():
        print(name + '=' + value)


if __name__ == '__main__':
    main()
