import io
import json
import unittest
from contextlib import redirect_stdout
from types import SimpleNamespace
from urllib.parse import urlencode
from unittest.mock import patch

import verify_native_import_search as task
from verify_eink_login import ProbeError
from verify_native_import_search import ScopedNativeSearch, main, shape, source_query


class Response:
    status = 200
    def __enter__(self): return self
    def __exit__(self, *_args): pass
    def read(self, _limit): return b'{"result": []}'


class Opener:
    def __init__(self): self.calls = 0
    def open(self, request, timeout):
        self.calls += 1
        assert request.get_method() == 'GET'
        return Response()


class NativeImportSearchTests(unittest.TestCase):
    def setUp(self):
        self.opener = Opener()
        self.probe = ScopedNativeSearch('CB_abc123', '关键词', self.opener)
        self.query = dict(bookId='CB_abc123', keyword='关键词', count=10, fragmentSize=150, maxIdx=0, onlyCount=0)
        self.url = 'https://i.weread.qq.com/book/search?' + urlencode(self.query)
        self.credentials = {'vid': '1', 'accessToken': 'token'}

    def test_only_exact_one_shot_get_is_allowed(self):
        for url, body in ((self.url.replace('i.weread.qq.com', 'other.example'), None),
                          (self.url.replace('count=10', 'count=11'), None),
                          (self.url + '&count=10', None),
                          (self.url + '&isLocate=1', None),
                          (self.url, {})):
            with self.assertRaises(ValueError):
                self.probe.request('native_search', url, body=body, credentials=self.credentials)
        self.assertEqual(self.opener.calls, 0)
        self.probe.request('native_search', self.url, credentials=self.credentials)
        with self.assertRaises(ValueError):
            self.probe.request('native_search', self.url, credentials=self.credentials)
        self.assertEqual(self.opener.calls, 1)

    def test_numeric_control_uses_the_same_read_only_scope(self):
        probe = ScopedNativeSearch('42', '关键词', self.opener)
        url = 'https://i.weread.qq.com/book/search?' + urlencode(probe.query())
        with self.assertRaises(ValueError):
            probe.request('native_search', url.replace('bookId=42', 'bookId=43'), credentials=self.credentials)
        self.assertEqual(self.opener.calls, 0)
        probe.request('native_search', url, credentials=self.credentials)
        self.assertEqual(self.opener.calls, 1)
        for book, keyword in (('042', '关键词'), ('CB_abc123', '关键\n词')):
            with self.assertRaises(ValueError):
                ScopedNativeSearch(book, keyword, self.opener)

    def test_projection_never_outputs_private_values(self):
        value = {'result': [{'chapterUid': 'secret chapter', 'abstract': 'secret keyword',
                             'posBegin': 12, 'posEnd': 15, 'untrusted': 'private'}]}
        observed = shape(value, 'secret chapter', 'keyword', (12, 15))
        self.assertTrue(observed['target_text_in_abstract'])
        self.assertTrue(observed['target_exact_coordinates'])
        self.assertNotIn('secret', json.dumps(observed))
        self.assertNotIn('private', json.dumps(observed))

    def test_abstract_is_evidence_of_text_but_does_not_supply_coordinates(self):
        observed = shape({'result': [{'chapterUid': 12, 'abstract': '正文关键词'}]}, '12', '关键词', (1, 4))
        self.assertTrue(observed['target_text_in_abstract'])
        self.assertFalse(observed['target_exact_coordinates'])
        observed = shape({'result': [{'chapterUid': 12, 'posBegin': True, 'posEnd': 4}]}, '12', '关键词', (1, 4))
        self.assertFalse(observed['target_exact_coordinates'])
        observed = shape({'result': [{'chapterUid': 12}, {'chapterUid': 13, 'abstract': '正文关键词'}]},
                         '12', '关键词', (1, 4))
        self.assertFalse(observed['target_text_in_abstract'])

    def test_txt_source_query_uses_raw_utf16_and_visible_epub_uses_single_segment(self):
        self.assertEqual(source_query('📚\r\n甲乙丙丁', 'web_txt'), ('甲乙丙丁', (4, 8)))
        self.assertEqual(source_query('<html><body><p>甲乙丙丁</p><p>戊己庚辛</p></body></html>', 'web_xhtml')[0], '甲乙丙丁')
        self.assertIsNone(source_query('甲乙\n丙丁', 'web_txt'))

    def test_rejected_epub_control_does_not_start_txt(self):
        native = SimpleNamespace(inspect=lambda *_args: ({'book_id': '42', 'expected': {'format': 'epub'}},
            {'uid': 12}, {'source': '<html><body><p>甲乙丙丁</p></body></html>'.encode(), 'html': True}))
        report = {}
        with patch.object(task, 'ChapterProbe', return_value=native), \
                patch.object(task, 'native_search', return_value={'accepted': False, 'http_status': 401}) as search, \
                patch.object(task, 'TxtProbe', side_effect=AssertionError('unexpected TXT probe')) as txt:
            task.paired_controls({}, self.credentials, {'42'}, report)
        search.assert_called_once()
        txt.assert_not_called()
        self.assertEqual(report, {'ordinary_epub': {'accepted': False, 'http_status': 401}})

    def test_shelf_authentication_failure_prevents_all_searches(self):
        native = SimpleNamespace(report={'stages': [{'status': 401}]}, request=lambda *_a, **_kw: None)
        with patch.object(task, 'SessionStore') as web_store, patch.object(task, 'NativeSessionStore') as native_store, \
                patch.object(task, 'ChapterProbe', return_value=native), patch.object(task, 'native_search') as search, \
                patch.object(native, 'request', side_effect=ProbeError('shelf: HTTP 401')), redirect_stdout(io.StringIO()) as output:
            web_store.return_value.load.return_value = {'vid': '1'}
            native_store.return_value.load.return_value = dict(self.credentials)
            self.assertEqual(main(['--saved-session', '--control-samples']), 1)
        search.assert_not_called()
        observed = json.loads(output.getvalue())
        self.assertEqual(observed['native_shelf_http'], 401)
        self.assertEqual(observed['native_search_gets'], 0)

    def test_default_does_not_load_sessions(self):
        with patch('verify_native_import_search.SessionStore', side_effect=AssertionError('opened')):
            with redirect_stdout(io.StringIO()): self.assertEqual(main([]), 0)


if __name__ == '__main__': unittest.main()
