#!/usr/bin/env python3
"""Compare one imported-book search with native E-Ink, without account writes.

Offline by default. Source, identifiers, keywords and credentials remain in
memory. Optional ordinary EPUB and TXT controls use the same saved grant.
"""
import argparse
import json
import resource
import re
from urllib.parse import parse_qs, urlencode, urlsplit

from secure_native_session import NativeSessionStore
from secure_weread_session import SessionStore
from shelf_flag_change_contract import state_hash
from txt_coordinates import PlainSource
from verify_cb_book_search import SearchProbe
from verify_cb_progress import cb_id
from verify_cb_reading import baseline_position, readable_chapters
from verify_cb_search_boundaries import segment_queries
from verify_eink_login import BASE as NATIVE_BASE, NativeProbe, ProbeError
from verify_native_chapter_package import ChapterProbe
from verify_native_discovery import identity
from verify_txt_reading import TxtProbe
from verify_web_source_progress import BASE, versions


class ScopedNativeSearch(NativeProbe):
    def __init__(self, book, keyword, opener=None):
        super().__init__(opener)
        if (not (cb_id(book) or isinstance(book, str) and identity(book) == book)
                or not isinstance(keyword, str) or not 1 <= len(keyword.encode()) <= 160
                or re.search(r'[\x00-\x1f\x7f]', keyword)):
            raise ValueError('scope')
        self.book, self.keyword, self.used = book, keyword, set()

    def query(self):
        return dict(bookId=self.book, keyword=self.keyword, count=10, fragmentSize=150, maxIdx=0, onlyCount=0)

    def request(self, stage, url, body=None, credentials=None, timeout=15):
        parsed = urlsplit(url)
        expected = {key: [str(value)] for key, value in self.query().items()}
        if (stage != 'native_search' or stage in self.used or body is not None or not credentials
                or parsed.scheme != 'https' or parsed.netloc != 'i.weread.qq.com'
                or parsed.path != '/book/search' or parsed.fragment
                or parse_qs(parsed.query, keep_blank_values=True) != expected):
            raise ValueError('scope')
        self.used.add(stage)
        return super().request(stage, url, credentials=credentials, timeout=timeout)


def shape(value, chapter, keyword, position):
    """Expose recognized shape only; do not infer coordinates from snippets."""
    top = {key: key in value for key in ('result', 'results', 'totalCount', 'hasMore', 'maxIdx')}
    rows = value.get('result', value.get('results'))
    result = {'fields_present': top, 'rows_are_list': isinstance(rows, list)}
    if not isinstance(rows, list) or len(rows) > 100:
        return result
    result.update(rows=len(rows), rows_are_objects=all(isinstance(row, dict) for row in rows))
    if not result['rows_are_objects']:
        return result
    keys = ('chapterUid', 'chapterIdx', 'abstract', 'posBegin', 'posEnd', 'matchWords',
            'chapterOffset', 'matchIndex', 'matchLength', 'range', 'start', 'end')
    result['row_fields_present'] = {key: any(key in row for row in rows) for key in keys}
    result['target_chapter_present'] = any(str(row.get('chapterUid')) == chapter for row in rows)
    result['target_text_in_abstract'] = any(str(row.get('chapterUid')) == chapter
        and isinstance(row.get('abstract'), str) and keyword in row['abstract'] for row in rows)
    result['target_exact_coordinates'] = any(str(row.get('chapterUid')) == chapter
        and type(row.get('posBegin')) is int and type(row.get('posEnd')) is int
        and (row.get('posBegin'), row.get('posEnd')) == position for row in rows)
    return result


def source_query(raw, kind):
    if kind == 'web_xhtml':
        candidates = segment_queries(raw)
        return candidates[-1] if candidates else None
    if kind != 'web_txt':
        return None
    model = PlainSource(raw)
    for pattern in (r'[\u4e00-\u9fff]{4}', r'\b[A-Za-z]{4,16}\b'):
        for number, match in enumerate(re.finditer(pattern, raw[:20000])):
            if number >= 128:
                break
            if model.flat.count(match[0]) == 1:
                return match[0], (model.offsets[match.start()], model.offsets[match.end()])


def native_search(grant, book, chapter, query, report):
    keyword, expected = query
    probe = ScopedNativeSearch(book, keyword)
    report['native_search_gets'] += 1
    try:
        response = probe.request('native_search', NATIVE_BASE + '/book/search?' + urlencode(probe.query()), credentials=grant)
    except ProbeError:
        event = probe.report['stages'][-1]
        return dict(accepted=False, http_status=event.get('status', 0), api_rejected='error_code' in event)
    status = probe.report['stages'][-1]['status']
    if status != 200:
        return dict(accepted=False, http_status=status, api_rejected=False)
    return dict(shape(response, chapter, keyword, expected), accepted=True, http_status=status)


def authenticate_web(web, saved):
    web.vid = saved['vid']
    for key, value in saved['cookies'].items():
        web.set_cookie(key, value)
    web.verify_account()


def verify_web_search(web, query):
    keyword, expected = query
    web.keyword = keyword
    web.search_url = BASE + '/web/book/search_v2?' + urlencode(dict(bookId=web.book_id, chapterUid=web.chapter,
        keyword=keyword, posBegin=0, posEnd=0, mode='scrollDown', count=50))
    response = web.request('search_short', web.search_url)
    rows = response.get('results')
    more = response.get('scrollDownHasMore')
    if not isinstance(rows, list) or len(rows) > 100 or type(more) is not int or more not in (0, 1):
        raise ValueError('web_search_shape')
    return any(isinstance(row, dict) and str(row.get('chapterUid')) == web.chapter
        and isinstance(row.get('matchWords'), list) and len(row['matchWords']) <= 1000
        and any(isinstance(word, dict) and word.get('word') == keyword
            and type(word.get('posBegin')) is int and type(word.get('posEnd')) is int
            and (word.get('posBegin'), word.get('posEnd')) == expected for word in row['matchWords']) for row in rows)


def paired_controls(saved, grant, admitted, report):
    """One standard EPUB and one standard TXT search on the same E-Ink grant."""
    probe = ChapterProbe()
    phase = 'ordinary_epub_source'
    try:
        sample, chapter, content = probe.inspect(grant, 0)
        if sample['book_id'] not in admitted or sample['expected']['format'] != 'epub' or not content['html']:
            raise ValueError('source_unavailable')
        query = source_query(content['source'].decode(), 'web_xhtml')
        if not query:
            raise ValueError('source_unavailable')
        report['ordinary_epub'] = native_search(grant, sample['book_id'], str(chapter['uid']), query, report)
        if not report['ordinary_epub']['accepted']:
            return
        phase = 'ordinary_txt_source'
        txt = TxtProbe()
        try:
            authenticate_web(txt, saved)
            if not txt.find_sample(limit=8) or txt.book_id not in admitted:
                raise ValueError('source_unavailable')
            query = source_query(txt.sample['plain'], 'web_txt')
            if not query:
                raise ValueError('source_unavailable')
            report['ordinary_txt'] = native_search(grant, txt.book_id, txt.chapter, query, report)
        finally:
            txt.sample = None
            txt.close()
    except Exception:
        report['control_incomplete_phase'] = phase


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--saved-session', action='store_true')
    parser.add_argument('--book-index', type=int, choices=range(1, 9), default=1)
    parser.add_argument('--control-samples', action='store_true', help='also check one ordinary EPUB and TXT on the same grant')
    args = parser.parse_args(argv)
    if args.control_samples and not args.saved_session:
        parser.error('--control-samples requires --saved-session')
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    report = {'result': 'OFFLINE_ONLY', 'account_data_writes': 0, 'authentication_posts': 0,
              'native_search_gets': 0, 'private_data_saved': False}
    if not args.saved_session:
        print(json.dumps(report)); return 0
    saved = grant = control = None
    web = SearchProbe()
    report['result'] = 'UNVERIFIED'
    phase = 'session'
    try:
        saved = SessionStore().load()
        grant = NativeSessionStore().load(saved['vid'])
        phase = 'native_shelf'
        control = ChapterProbe()
        shelf = control.request('shelf', NATIVE_BASE + '/shelf/sync', credentials=grant)
        report['native_shelf_http'] = control.report['stages'][-1]['status']
        shelf_before = state_hash(shelf)
        admitted = {str(row['bookId']) for row in shelf['books']}
        phase = 'web_session'
        authenticate_web(web, saved)
        samples = web.prepare(args.book_index)
        if len(samples) != 1 or samples[0]['book_id'] not in admitted:
            raise ValueError('source_unavailable')
        sample = samples[0]
        query = source_query(sample['source'], sample['source_format'])
        if not query: raise ValueError('source_unavailable')
        web.book_id, web.chapter = sample['book_id'], sample['chapter_uid']
        pos_url = BASE + '/web/book/getProgress?' + urlencode({'bookId': web.book_id})
        before = baseline_position(web.request('search_progress_before', pos_url), web.book_id)
        first, chapters = readable_chapters(web.request('search_catalog_before', BASE + '/web/book/chapterInfos',
            {'bookIds': [web.book_id]}), web.book_id)
        if before != sample['baseline'] or chapters != sample['chapters']: raise ValueError('baseline_changed')
        if args.control_samples:
            phase = 'web_search'
            report['web_search_target_matches_source'] = verify_web_search(web, query)
        phase = 'native_search'
        report['native_response'] = native_search(grant, web.book_id, web.chapter, query, report)
        if args.control_samples and report['native_response']['accepted']:
            paired_controls(saved, grant, admitted, report)
        if args.control_samples:
            report['control_samples_completed'] = all(report.get(kind, {}).get('accepted') is True
                for kind in ('ordinary_epub', 'ordinary_txt'))
        phase = 'readback'
        after = baseline_position(web.request('search_progress_after', pos_url), web.book_id)
        later, later_chapters = readable_chapters(web.request('search_catalog_after', BASE + '/web/book/chapterInfos',
            {'bookIds': [web.book_id]}), web.book_id)
        shelf = web.request('shelf_after', BASE + '/web/shelf/sync')
        if (before != after or chapters != later_chapters or versions(first) != versions(later)
                or [str(row['bookId']) for row in shelf['books']] != web.shelf_ids
                or state_hash(control.request('shelf', NATIVE_BASE + '/shelf/sync', credentials=grant)) != shelf_before):
            raise ValueError('baseline_changed')
        web.verify_account()
        report.update(result='NATIVE_IMPORT_SEARCH_CHECKED', position_unchanged=True,
                      catalog_unchanged=True, shelf_unchanged=True, native_shelf_unchanged=True)
    except Exception as exc:
        report['phase'] = phase
        if str(exc) in {'source_unavailable', 'baseline_changed', 'scope', 'web_search_shape'}: report['reason'] = str(exc)
        if phase == 'native_shelf' and control and control.report['stages']:
            report['native_shelf_http'] = control.report['stages'][-1].get('status', 0)
    finally:
        web.close()
        if saved: saved.clear()
        if grant: grant.clear()
    print(json.dumps(report, ensure_ascii=False))
    return int(report['result'] != 'NATIVE_IMPORT_SEARCH_CHECKED'
               or args.control_samples and not report.get('control_samples_completed'))


if __name__ == '__main__': raise SystemExit(main())
