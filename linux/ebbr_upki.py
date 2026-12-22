"""Prime only the initial Ubuntu revocation filter on a slow hart, as the upki user."""

import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile


ORIGIN = 'https://upki.ubuntu.com/revocation/'


def download(name, limit):
    # The stock fetcher's per-request deadline is shorter than one full filter
    # transfer on KU15P. Keep HTTPS verification and bound both time and size.
    return subprocess.check_output([
        'curl', '--fail', '--silent', '--show-error', '--proto', '=https',
        '--connect-timeout', '60', '--max-time', '300', '--max-filesize', str(limit),
        ORIGIN + name,
    ])


def prime(cache):
    manifest = json.loads(download('manifest.json', 1024 * 1024))
    for entry in manifest['files']:
        name = entry['filename']
        if not re.fullmatch(r'[0-9]{8}-[0-9]+-default\.filter', name):
            continue
        dest = cache / name
        if dest.exists():
            return
        size = entry['size']
        if not 0 < size <= 32 * 1024 * 1024:
            raise ValueError('unexpected revocation filter size')
        data = download(name, size)
        if len(data) != size or hashlib.sha256(data).hexdigest() != entry['hash']:
            raise ValueError('upki manifest mismatch')
        # Publish only a complete file. The stock service validates it against
        # its own manifest, downloads deltas and manages the remaining cache.
        with tempfile.NamedTemporaryFile(dir=cache) as tmp:
            tmp.write(data)
            tmp.flush()
            os.fchmod(tmp.fileno(), 0o644)
            os.link(tmp.name, dest)
        print('EBBR cached Ubuntu revocation filter', name, flush=True)
        return


if __name__ == '__main__':
    config = Path('/etc/upki/config.toml').read_text()
    if f'fetch-url = "{ORIGIN}"' in config.splitlines():
        prime(Path('/var/cache/upki/revocation'))
