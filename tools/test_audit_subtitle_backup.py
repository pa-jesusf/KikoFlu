"""Exercise the read-only Finder audit using a synthetic backup manifest."""
import hashlib
import sqlite3
import tempfile
import unicodedata
import unittest
from pathlib import Path

from audit_subtitle_backup import audit


class BackupAuditTest(unittest.TestCase):
    domain = 'AppDomain-com.meteor.kikoeruflutter'
    prefix = 'Documents/downloads/subtitle_library'

    def check_manifest(self, paths):
        with tempfile.TemporaryDirectory(prefix='subtitle-manifest-') as temp:
            manifest = Path(temp) / 'Manifest.db'
            with sqlite3.connect(manifest) as db:
                db.execute('CREATE TABLE Files (fileID TEXT PRIMARY KEY, '
                           'domain TEXT, relativePath TEXT)')
                for path, id_path in paths:
                    file_id = hashlib.sha1((self.domain + '-' + id_path).encode()).hexdigest()
                    db.execute('INSERT INTO Files VALUES (?, ?, ?)',
                               (file_id, self.domain, path))
            before = manifest.read_bytes()
            result = audit(manifest, self.domain, self.prefix)
            self.assertEqual(manifest.read_bytes(), before, 'audit must not edit the backup')
            return result

    def test_nfd_parent_and_child_pass(self):
        directory = unicodedata.normalize('NFD', self.prefix + '/é/が')
        paths = [self.prefix, directory.rsplit('/', 1)[0], directory, directory + '/a.lrc']
        result = self.check_manifest([(path, path) for path in paths])
        self.assertTrue(result['pass'])
        self.assertEqual(result['counts']['paths'], 4)
        self.assertEqual(result['counts']['subtitle_paths'], 1)

    def test_empty_library_with_app_markers_cannot_pass(self):
        paths = [self.prefix, self.prefix + '/.kikoflu-lock',
                 self.prefix + '/.kikoflu-library-id']
        result = self.check_manifest([(path, path) for path in paths])
        self.assertFalse(result['pass'])
        self.assertEqual(result['counts']['subtitle_paths'], 0)

    def test_visually_equal_parent_is_not_a_byte_equal_parent(self):
        nfc = self.prefix + '/é'
        nfd = unicodedata.normalize('NFD', nfc)
        child = nfc + '/a.lrc'
        result = self.check_manifest([(self.prefix, self.prefix), (nfd, nfd), (child, child)])
        self.assertFalse(result['pass'])
        self.assertEqual(result['counts']['parent_missing_or_different_bytes'], 1)
        self.assertEqual(result['counts']['non_nfd'], 1)

    def test_wrong_file_id_and_empty_library_cannot_pass(self):
        result = self.check_manifest([(self.prefix, self.prefix + '/other')])
        self.assertEqual(result['counts']['file_id_mismatch'], 1)
        self.assertFalse(result['pass'])
        self.assertFalse(self.check_manifest([])['pass'])


if __name__ == '__main__':
    unittest.main()
