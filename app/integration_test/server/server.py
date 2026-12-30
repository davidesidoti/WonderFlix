#!/usr/bin/env python3
"""Un Jellyfin finto per provare i titoli scaricati. Uso: server.py PORTA"""
import json, os, re, sys, threading, time, email.utils
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse, parse_qs
D = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'media')
U = 'a' * 32; TOK = 'tok-e2e'
cfg = {'rate': 6_000_000, 'token': TOK, 'mode': 'ok'}
files = {'f1' + '0' * 30: 'film.mkv', 'f2' + '0' * 30: 'film.mkv'}
S1, SE1 = '51' + '0' * 30, '52' + '0' * 30
EPS = ['e%d' % i + '0' * 30 for i in (1, 2, 3)]
for e in EPS: files[e] = 'ep.mkv'
files[EPS[2]] = 'dts.mkv'
CODEC = {'film.mkv': 'ac3', 'ep.mkv': 'eac3', 'dts.mkv': 'dts'}
ud = {i: {'Played': False, 'IsFavorite': False, 'PlaybackPositionTicks': 0, 'PlayCount': 0} for i in list(files) + [S1, SE1]}
log = open(os.path.join(os.path.dirname(D), 'requests.log'), 'a', buffering=1)
def source(i):
    ep = files[i] != 'film.mkv'
    st = [
        {'Index': 0, 'Type': 'Subtitle', 'Codec': 'subrip', 'IsExternal': True, 'Language': 'ita', 'DisplayTitle': 'Esterno', 'IsTextSubtitleStream': True, 'SupportsExternalStream': True, 'DeliveryMethod': 'External', 'DeliveryUrl': f'/Videos/{i}/{i}/Subtitles/0/0/Stream.srt?ApiKey={TOK}'},
        {'Index': 1, 'Type': 'Video', 'Codec': 'h264', 'Width': 1280, 'Height': 720, 'BitDepth': 8, 'VideoRange': 'SDR', 'AverageFrameRate': 24},
        {'Index': 2, 'Type': 'Audio', 'Codec': CODEC[files[i]], 'Language': 'ita', 'DisplayTitle': 'Italiano', 'IsDefault': True, 'Channels': 6},
        {'Index': 3, 'Type': 'Audio', 'Codec': CODEC[files[i]], 'Language': 'eng', 'DisplayTitle': 'English', 'Channels': 6},
        {'Index': 4, 'Type': 'Subtitle', 'Codec': 'subrip', 'IsExternal': False, 'Language': 'ita', 'DisplayTitle': 'Nel file', 'IsTextSubtitleStream': True, 'DeliveryMethod': 'Embed'}]
    return {'Id': i, 'Name': 'orig', 'Path': '/srv/' + files[i], 'Container': 'mkv', 'Size': os.path.getsize(f'{D}/{files[i]}'), 'RunTimeTicks': (25 if ep else 60) * 10**7, 'SupportsDirectPlay': True, 'SupportsDirectStream': True, 'SupportsTranscoding': False, 'DefaultAudioStreamIndex': 3 if i == EPS[1] else 2, 'DefaultSubtitleStreamIndex': 0, 'MediaStreams': st}
def item(i):
    b = {'Id': i, 'UserData': dict(ud[i]), 'ImageTags': {'Primary': 'p' + i[:2]}, 'BackdropImageTags': ['b' + i[:2]], 'ServerId': 's', 'People': [], 'Genres': ['Dramma']}
    if i == S1: return b | {'Type': 'Series', 'Name': 'Serie di prova', 'ProductionYear': 2020, 'ChildCount': 1, 'RecursiveItemCount': 3}
    if i == SE1: return b | {'Type': 'Season', 'Name': 'Stagione 1', 'IndexNumber': 1, 'SeriesId': S1, 'SeriesName': 'Serie di prova', 'ChildCount': 3}
    b |= {'MediaType': 'Video', 'MediaSources': [source(i)], 'RunTimeTicks': source(i)['RunTimeTicks'], 'LocationType': 'FileSystem', 'CanDownload': True}
    if i in EPS:
        n = EPS.index(i) + 1
        return b | {'Type': 'Episode', 'Name': f'Episodio {n}', 'IndexNumber': n, 'ParentIndexNumber': 1, 'SeriesId': S1, 'SeriesName': 'Serie di prova', 'SeasonId': SE1, 'SeasonName': 'Stagione 1', 'SeriesPrimaryImageTag': 'p51'}
    return b | {'Type': 'Movie', 'Name': 'Film uno' if i[:2] == 'f1' else 'Film due', 'ProductionYear': 2008, 'Overview': 'Un film di prova.'}
def page(ids): return {'Items': [item(i) for i in ids], 'TotalRecordCount': len(ids), 'StartIndex': 0}
USER = {'Id': U, 'Name': 'prova', 'Policy': {'IsAdministrator': False, 'EnableContentDownloading': True, 'EnableMediaPlayback': True}, 'Configuration': {'AudioLanguagePreference': 'ita', 'SubtitleMode': 'Default'}}
class H(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    def log_message(self, *a): pass
    def out(self, code, body=None, ctype='application/json', extra={}):
        data = body if isinstance(body, bytes) else (b'' if body is None else json.dumps(body).encode())
        self.send_response(code); self.send_header('Content-Type', ctype); self.send_header('Content-Length', str(len(data)))
        for k, v in extra.items(): self.send_header(k, v)
        self.end_headers()
        if self.command != 'HEAD': self.wfile.write(data)
    def do(self):
        u = urlparse(self.path); q = {k.lower(): v[0] for k, v in parse_qs(u.query).items()}; p = u.path
        n = int(self.headers.get('Content-Length') or 0); body = self.rfile.read(n) if n else b''
        rng = self.headers.get('Range')
        log.write(f"{time.strftime('%H:%M:%S')} {self.command} {p}{' ' + rng if rng else ''} ua={self.headers.get('User-Agent','')[:30]}\n")
        if p == '/__ctl':
            for k, v in q.items(): cfg[k] = int(v) if k == 'rate' else v
            return self.out(200, {**cfg, 'ud': ud})
        low = p.lower()
        if cfg['mode'] == 'down': self.close_connection = True; return
        if low == '/system/info/public': return self.out(200, {'Version': '12.4.0', 'ServerName': 'finto', 'Id': 's', 'StartupWizardCompleted': True})
        if low == '/quickconnect/enabled': return self.out(200, False)
        if low == '/users/authenticatebyname': return self.out(200, {'User': USER, 'AccessToken': cfg['token'], 'ServerId': 's'})
        m = re.match(r'^/items/(\w+)/images/(\w+)', low)
        if m: return self.out(200, open(f"{D}/{'back' if m[2] in ('backdrop','thumb') else 'poster'}.jpg", 'rb').read(), 'image/jpeg')
        if ('Token="%s"' % cfg['token']) not in (self.headers.get('Authorization') or '') and cfg['token'] not in u.query: return self.out(401)
        if low == '/users/me': return self.out(200, USER)
        m = re.match(r'^/(items|videos)/(\w+)/(download|stream)', low)
        if m and m[2] in files: return self.file(f'{D}/{files[m[2]]}')
        if re.search(r'/subtitles/0/', low): return self.out(200, open(f'{D}/ext.srt', 'rb').read(), 'text/plain')
        m = re.match(r'^/items/(\w+)/playbackinfo', low)
        if m and m[1] in files: return self.out(200, {'PlaySessionId': 'ps', 'MediaSources': [source(m[1])]})
        m = re.match(r'^/useritems/(\w+)/userdata', low)
        if m and m[1] in ud:
            if self.command == 'POST':
                log.write('   USERDATA ' + body.decode() + '\n')
                ud[m[1]].update({k: v for k, v in json.loads(body).items() if v is not None})
            return self.out(200, ud[m[1]])
        if low == '/useritems/resume': return self.out(200, page([i for i in files if ud[i]['PlaybackPositionTicks'] > 0]))
        if low == '/shows/nextup': return self.out(200, page([EPS[0]]))
        if re.match(r'^/shows/\w+/seasons', low): return self.out(200, page([SE1]))
        if re.match(r'^/shows/\w+/episodes', low): return self.out(200, page(EPS))
        if low == '/items':
            if 'ids' in q: return self.out(200, page([i for i in q['ids'].split(',') if i in ud]))
            t = q.get('includeitemtypes', 'Movie,Series')
            return self.out(200, page([i for i in ['f1' + '0' * 30, 'f2' + '0' * 30, S1] if item(i)['Type'] in t]))
        m = re.match(r'^/items/(\w+)$', low)
        if m and m[1] in ud: return self.out(200, item(m[1]))
        if low.startswith('/mediasegments/') or low.endswith('/similar'): return self.out(200, {'Items': [], 'TotalRecordCount': 0})
        if low.startswith('/sessions/'): return self.out(204)
        log.write('   ??? 404\n'); return self.out(404)
    def file(self, path):
        size = os.path.getsize(path); a, b, code = 0, size - 1, 200
        m = re.match(r'bytes=(\d+)-(\d*)', self.headers.get('Range') or '')
        if m: a = int(m[1]); b = int(m[2]) if m[2] else size - 1; code = 206
        self.send_response(code); self.send_header('Content-Type', 'video/x-matroska'); self.send_header('Accept-Ranges', 'bytes')
        self.send_header('Last-Modified', email.utils.formatdate(os.path.getmtime(path), usegmt=True)); self.send_header('Content-Length', str(b - a + 1))
        if code == 206: self.send_header('Content-Range', f'bytes {a}-{b}/{size}')
        self.end_headers()
        with open(path, 'rb') as f:
            f.seek(a); left = b - a + 1
            try:
                while left > 0:
                    if cfg['mode'] == 'down': self.close_connection = True; self.connection.close(); return
                    c = f.read(min(65536, left)); self.wfile.write(c); left -= len(c); time.sleep(len(c) / max(1, cfg['rate']))
            except OSError: log.write(f'   interrotto a {f.tell()}\n'); self.close_connection = True
    do_GET = do_POST = do_DELETE = do_HEAD = do
ThreadingHTTPServer(('127.0.0.1', int(sys.argv[1])), H).serve_forever()
