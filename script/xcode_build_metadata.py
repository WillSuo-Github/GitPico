#!/usr/bin/env python3
"""Write Xcode's derived Info.plist without changing source or project settings."""
import os
import base64
import plistlib
from datetime import datetime
from pathlib import Path
from zoneinfo import ZoneInfo
from urllib.parse import urlsplit

from build_number import build_number


def generate_metadata(environment):
    source = Path(environment['SRCROOT'])
    derived = Path(environment['DERIVED_FILE_DIR']) / 'GitPico-Info.plist'
    values = plistlib.loads((source / 'Configuration/GitPico-Info.plist').read_bytes())
    previous = []
    candidates = [derived, source / 'dist/GitPico.app/Contents/Info.plist']
    if environment.get('TARGET_BUILD_DIR') and environment.get('INFOPLIST_PATH'):
        candidates.append(Path(environment['TARGET_BUILD_DIR']) / environment['INFOPLIST_PATH'])
    for candidate in candidates:
        try:
            value = str(plistlib.loads(candidate.read_bytes()).get('CFBundleVersion', ''))
            if len(value) == 14 and value.isdecimal():
                previous.append(value)
        except (OSError, plistlib.InvalidFileException):
            pass
    values['CFBundleVersion'] = build_number(datetime.now(ZoneInfo('Asia/Shanghai')), max(previous, default=''))
    feed = environment.get('GITPICO_UPDATE_FEED_URL', '').strip()
    key = environment.get('GITPICO_UPDATE_PUBLIC_KEY', '').strip()
    public_key_file = source / 'Configuration/SparklePublicKey.txt'
    if 'GITPICO_UPDATE_PUBLIC_KEY' not in environment and values.get('GitPicoUpdateRepository') and public_key_file.is_file():
        key = public_key_file.read_text().strip()
    if key and not feed and values.get('GitPicoUpdateRepository'):
        feed = 'https://github.com/' + values['GitPicoUpdateRepository'] + '/releases/latest/download/appcast.xml'
    if feed or key:
        address = urlsplit(feed)
        if address.scheme != 'https' or not address.hostname or address.username or address.password or address.fragment:
            raise ValueError('Update feed must be an HTTPS URL without embedded credentials or fragment.')
        if len(base64.b64decode(key, validate=True)) != 32:
            raise ValueError('Update verification key must be a base64 Ed25519 public key.')
        values.update(SUFeedURL=feed, SUPublicEDKey=key, SUEnableAutomaticChecks=True, SUAutomaticallyUpdate=True, SUScheduledCheckInterval=3600, SUVerifyUpdateBeforeExtraction=True, SURequireSignedFeed=True, SUShowReleaseNotes=False)
    if 'GITPICO_SENTRY_DSN' in environment:
        dsn = environment['GITPICO_SENTRY_DSN'].strip()
        if dsn:
            parsed = urlsplit(dsn)
            if parsed.scheme != 'https' or not parsed.hostname or not parsed.username or parsed.password or parsed.fragment or parsed.query:
                raise ValueError('Sentry DSN must be an HTTPS ingest URL with a public key and no password, query or fragment.')
            values['GitPicoSentryDSN'] = dsn
        else:
            values.pop('GitPicoSentryDSN', None)
    derived.parent.mkdir(parents=True, exist_ok=True)
    temporary = derived.with_suffix('.plist.tmp')
    temporary.write_bytes(plistlib.dumps(values))
    temporary.replace(derived)
    print('GitPico development build: ' + values['CFBundleVersion'])
    return values['CFBundleVersion']


if __name__ == '__main__':
    generate_metadata(os.environ)
