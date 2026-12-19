import importlib.util
import os
from pathlib import Path
import sqlite3
import sys
import tempfile
import unittest

class ContentSnapshotTests(unittest.TestCase):
    def test_unchanged_snapshot_keeps_version(self):
        with tempfile.TemporaryDirectory() as task_dir:
            root = Path(task_dir)
            os.environ['VIOLET_EXPORT_ROOT'] = str(root / 'export')
            os.environ['VIOLET_SYNC_STATE'] = str(root / 'state')
            module_dir = Path(__file__).resolve().parents[1] / 'mobile-db'
            sys.path.insert(0, str(module_dir))
            spec = importlib.util.spec_from_file_location('snapshot_server', module_dir / 'server.py')
            server = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(server)
            source = root / 'source.db'
            with sqlite3.connect(source) as db:
                db.execute('CREATE TABLE HitomiColumnModel (Id INTEGER PRIMARY KEY, Language TEXT, Title TEXT)')
                db.executemany('INSERT INTO HitomiColumnModel VALUES (?, ?, ?)', [(1,'korean','first'),(2,'english','excluded')])
            original_connect = sqlite3.connect
            def connect(path, *args, **kwargs):
                if path == 'file:/content-data/data.db?mode=ro':
                    path = f'file:{source}?mode=ro'
                return original_connect(path, *args, **kwargs)
            from unittest.mock import patch
            with patch.object(server.sqlite3, 'connect', side_effect=connect):
                server.make_snapshot()
                output = server.ROOT / 'rawdata-korean.db'
                original_time = output.stat().st_mtime_ns
                server.make_snapshot()
                self.assertEqual(output.stat().st_mtime_ns, original_time)
                with original_connect(source) as db:
                    db.execute("UPDATE HitomiColumnModel SET Title='updated' WHERE Id=1")
                server.make_snapshot()
                self.assertNotEqual(output.stat().st_mtime_ns, original_time)
                with original_connect(output) as db:
                    self.assertEqual(db.execute('SELECT Id, Title FROM HitomiColumnModel').fetchall(), [(1,'updated')])
            for name in ('VIOLET_EXPORT_ROOT','VIOLET_SYNC_STATE'):
                os.environ.pop(name, None)
            sys.path.remove(str(module_dir))

    def test_refresh_step_runs_only_on_hsync_request_or_missing_snapshot(self):
        with tempfile.TemporaryDirectory() as task_dir:
            root = Path(task_dir)
            os.environ['VIOLET_EXPORT_ROOT'] = str(root / 'export')
            os.environ['VIOLET_SYNC_STATE'] = str(root / 'state')
            module_dir = Path(__file__).resolve().parents[1] / 'mobile-db'
            sys.path.insert(0, str(module_dir))
            try:
                spec = importlib.util.spec_from_file_location('snapshot_server_loop', module_dir / 'server.py')
                server = importlib.util.module_from_spec(spec)
                spec.loader.exec_module(server)
                request = root / '.violet-snapshot-request'
                output = server.ROOT / 'rawdata-korean.db'
                calls = []
                now = [100.0]

                def fake_snapshot():
                    calls.append(now[0])
                    output.write_bytes(b'snapshot')

                from unittest.mock import patch
                with patch.object(server, 'make_snapshot', side_effect=fake_snapshot):
                    # Missing initial snapshot triggers once on startup.
                    ran, next_refresh, retry_at = server.refresh_step(
                        request, output, None, None, interval=0, clock=lambda: now[0]
                    )
                    self.assertTrue(ran)
                    self.assertIsNone(next_refresh)
                    self.assertIsNone(retry_at)
                    self.assertEqual(len(calls), 1)

                    # Even hours later, without an hsync request, no snapshot rebuild happens.
                    now[0] += 7200.0
                    ran, next_refresh, retry_at = server.refresh_step(
                        request, output, next_refresh, retry_at, interval=0, clock=lambda: now[0]
                    )
                    self.assertFalse(ran)
                    self.assertEqual(len(calls), 1)

                    # An hsync completion marker triggers snapshot generation and is consumed.
                    request.write_text('', encoding='utf-8')
                    ran, next_refresh, retry_at = server.refresh_step(
                        request, output, next_refresh, retry_at, interval=0, clock=lambda: now[0]
                    )
                    self.assertTrue(ran)
                    self.assertFalse(request.exists())
                    self.assertEqual(len(calls), 2)

                # Transient failures back off and retry after retry_delay.
                request.write_text('', encoding='utf-8')
                with patch.object(server, 'make_snapshot', side_effect=RuntimeError('db busy')):
                    ran, next_refresh, retry_at = server.refresh_step(
                        request, output, next_refresh, retry_at, interval=0, retry_delay=60, clock=lambda: now[0]
                    )
                    self.assertFalse(ran)
                    self.assertFalse(request.exists())
                    self.assertEqual(retry_at, now[0] + 60)

                with patch.object(server, 'make_snapshot', side_effect=fake_snapshot):
                    now[0] += 30.0
                    ran, next_refresh, retry_at = server.refresh_step(
                        request, output, next_refresh, retry_at, interval=0, retry_delay=60, clock=lambda: now[0]
                    )
                    self.assertFalse(ran)
                    self.assertEqual(len(calls), 2)

                    now[0] += 30.0
                    ran, next_refresh, retry_at = server.refresh_step(
                        request, output, next_refresh, retry_at, interval=0, retry_delay=60, clock=lambda: now[0]
                    )
                    self.assertTrue(ran)
                    self.assertIsNone(retry_at)
                    self.assertEqual(len(calls), 3)
            finally:
                for name in ('VIOLET_EXPORT_ROOT', 'VIOLET_SYNC_STATE'):
                    os.environ.pop(name, None)
                sys.path.remove(str(module_dir))

if __name__ == '__main__':
    unittest.main()
