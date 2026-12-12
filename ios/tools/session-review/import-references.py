#!/usr/bin/env python3
"""Download public App Store reference screenshots with provenance; never install apps."""
import concurrent.futures
import datetime
import json
import re
from pathlib import Path
import urllib.request

ROOT = Path(__file__).resolve().parents[2] / '.lab-output/review'
APPS = {'chatgpt': '6448311069', 'claude': '6473753684', 'cursor': '6767085653', 'happy': '6748571505'}


def download(app):
    key, identifier = app
    url = f'https://itunes.apple.com/lookup?id={identifier}&country=us'
    with urllib.request.urlopen(url, timeout=30) as response:
        record = json.load(response)['results'][0]
    folder = ROOT / 'references' / key
    folder.mkdir(parents=True, exist_ok=True)
    (folder / 'store-metadata.json').write_text(json.dumps(record, indent=2) + '\n')
    images = []
    for index, source in enumerate(record.get('screenshotUrls', []), 1):
        source = re.sub(r'/\d+x\d+bb\.(jpg|png)$', '/1242x2688bb.png', source)
        filename = f'references/{key}/{index:02}.png'
        target = ROOT / filename
        if not target.exists():
            with urllib.request.urlopen(source, timeout=30) as response:
                target.write_bytes(response.read())
        images.append({'file': filename, 'sourceURL': source, 'index': index})
    return {'id': key, 'name': record['trackName'], 'version': record['version'],
            'storeURL': record['trackViewUrl'], 'retrievedAt': datetime.datetime.now(datetime.timezone.utc).isoformat(),
            'evidence': 'Publisher App Store promotional screenshots, not hands-on captures', 'images': images}


if __name__ == '__main__':
    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as executor:
        apps = list(executor.map(download, APPS.items()))
    path = ROOT / 'references.json'
    path.write_text(json.dumps({'apps': apps}, indent=2) + '\n')
    print(json.dumps({app['name']: len(app['images']) for app in apps}))
