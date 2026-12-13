#!/usr/bin/env python3
"""Read-only Finder Manifest.db audit. Never edits a backup or application data."""
import argparse
import hashlib
import json
import sqlite3
import unicodedata
from pathlib import Path

SUBTITLE_EXTENSIONS = ('.vtt', '.srt', '.lrc', '.txt', '.ass', '.ssa',
                       '.sub', '.idx', '.sbv', '.dfxp', '.ttml')


def audit(manifest, domain, prefix):
    uri = Path(manifest).resolve().as_uri() + '?mode=ro'
    counts = {'paths': 0, 'subtitle_paths': 0, 'non_nfd': 0, 'file_id_mismatch': 0,
              'parent_missing_or_different_bytes': 0}
    examples = []
    with sqlite3.connect(uri, uri=True) as db:
        cursor = db.execute(
            'SELECT relativePath, fileID FROM Files WHERE domain = ? '
            'AND (relativePath = ? OR substr(relativePath, 1, length(?)) = ?)',
            (domain, prefix, prefix + '/', prefix + '/'))
        for path, file_id in cursor:
            counts['paths'] += 1
            if path != prefix and path.lower().endswith(SUBTITLE_EXTENSIONS):
                counts['subtitle_paths'] += 1
            problems = []
            if path != unicodedata.normalize('NFD', path):
                counts['non_nfd'] += 1
                problems.append('non_nfd')
            expected = hashlib.sha1((domain + '-' + path).encode('utf-8')).hexdigest()
            if expected != file_id:
                counts['file_id_mismatch'] += 1
                problems.append('file_id_mismatch')
            if path != prefix:
                parent = path.rsplit('/', 1)[0]
                parent_id = hashlib.sha1((domain + '-' + parent).encode('utf-8')).hexdigest()
                found = db.execute('SELECT relativePath FROM Files WHERE fileID = ? '
                                   'AND domain = ?', (parent_id, domain)).fetchone()
                if found is None or found[0].encode('utf-8') != parent.encode('utf-8'):
                    counts['parent_missing_or_different_bytes'] += 1
                    problems.append('parent_missing_or_different_bytes')
            if problems and len(examples) < 20:
                examples.append({'path': path, 'utf8_hex': path.encode('utf-8').hex(),
                                 'problems': problems})
    return {'counts': counts, 'examples': examples,
            'pass': counts['subtitle_paths'] > 0 and not any(
                counts[k] for k in ('non_nfd', 'file_id_mismatch',
                                    'parent_missing_or_different_bytes'))}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('manifest', help='Unencrypted/decrypted read-only Manifest.db copy')
    parser.add_argument('--domain', default='AppDomain-com.meteor.kikoeruflutter')
    parser.add_argument('--prefix', default='Documents/downloads/subtitle_library')
    args = parser.parse_args()
    result = audit(args.manifest, args.domain, args.prefix)
    print(json.dumps(result, ensure_ascii=False, indent=2))
    return 0 if result['pass'] else 1


if __name__ == '__main__':
    raise SystemExit(main())
