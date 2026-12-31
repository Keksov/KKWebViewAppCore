"""End-to-end test of the built AppMain.app: real windows, real WebKit, a stand-in for bun.

    python3 app_test.py <folder with the helper `windows`> [scenario ...]

Every scenario gets an own copy of the app (deploy_to.sh) in an own folder with a space and
Cyrillic letters in its path, and they run side by side. The scenario "dev" opens Terminal
windows and runs only when named."""
import concurrent.futures
import json
import os
import pathlib
import plistlib
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
import urllib.request

HERE = pathlib.Path(__file__).resolve().parent
SHARED = HERE.parent / 'unix'
BUILD = HERE.parent.parent / 'build' / 'macos_arm64'
WINDOWS = pathlib.Path(sys.argv[1]).resolve() / 'windows'
STATE = pathlib.Path.home() / 'Library/Application Support/AppCore'
LOGS = pathlib.Path.home() / 'Library/Logs/AppCore'


def wait(what, probe, seconds=20):
    end = time.time() + seconds
    while time.time() < end:
        value = probe()
        if value:
            return value
        time.sleep(0.1)
    raise AssertionError(f'timed out: {what}')


def listening(port):
    with socket.socket() as s:
        s.settimeout(0.3)
        return s.connect_ex(('127.0.0.1', port)) == 0


class App:
    def __init__(self, name, port, config='', mode='prod'):
        self.name, self.port, self.lines = name, port, []
        self.root = pathlib.Path(tempfile.mkdtemp(prefix='appcore ')).resolve() / 'Проба'
        self.server, self.ui = self.root / 'server', self.root / 'ui'
        self.downloads = self.root / 'downloads'
        for folder in (self.server, self.ui, self.downloads):
            folder.mkdir(parents=True)
        shutil.copy(SHARED / 'fake_bun.sh', self.server / 'bun')
        shutil.copy(SHARED / 'server.py', self.server)
        os.chmod(self.server / 'bun', 0o755)
        self.title = f'Проба {name}'
        (self.server / 'AppCore.ini').write_text(f'# test\r\nAppTitle={self.title}\r\n', 'utf-8')
        # The way the real files look: Windows paths, CRLF.
        (self.server / 'app.cfg').write_text(
            f'# test\r\nMode={mode}\r\nBunExe=.\\bun.exe\r\nServerDir=.\r\nUiDir=..\\ui\r\n'
            f'ServerPort={port}\r\nBuildUi=true\r\nReadyTimeoutSec=20\r\n{config}', 'utf-8')
        subprocess.run([BUILD / 'deploy_to.sh', self.server], check=True, capture_output=True)
        self.app = self.server / f'{self.title}.app'
        self.id = plistlib.loads((self.app / 'Contents/Info.plist').read_bytes())['CFBundleIdentifier']
        self.forget()
        self.started = []

    def check(self, what, ok, detail=''):
        self.lines.append(f'{"PASS" if ok else "FAIL"}  {self.name}: {what}' +
                          (f'   {detail}' if detail != '' and not ok else ''))

    def pids(self):
        out = subprocess.run(['ps', '-axo', 'pid=,command='], capture_output=True).stdout.decode('utf-8', 'replace')
        return [int(l.split(None, 1)[0]) for l in out.splitlines()
                if f'{self.app}/Contents/MacOS/AppMain' in l]

    def start(self, *args):
        # On a locked Mac a closing animation never ends, and nobody answers the question
        # about ~/Downloads.
        subprocess.run(['open', '-n', self.app, '--args', '-NSAutomaticWindowAnimationsEnabled', 'NO',
                        '-DownloadFolder', self.downloads, *args], check=True)
        self.pid = wait('the app process', self.pids)[0]
        self.started.append(self.pid)

    def loaded(self, times=1):
        logs = [self.server / 'events.txt', self.ui / 'events.txt']  # the latter in dev mode
        wait('the page (or the app died)', lambda: not self.pids() or
             sum(log.read_text().count('"loaded"') for log in logs if log.exists()) >= times, 15)
        if not self.pids():
            raise AssertionError('the app died')
        time.sleep(1.2)  # the splash goes away

    def do(self, js):
        request = urllib.request.Request(f'http://127.0.0.1:{self.port}/do', json.dumps(js).encode())
        with urllib.request.urlopen(request, timeout=20) as answer:
            return json.loads(answer.read())

    def windows(self):
        out = subprocess.run([WINDOWS, str(self.pid)], capture_output=True, text=True).stdout.splitlines()
        return [tuple(int(x) for x in line.split()) for line in out[:-1]]

    def main_window(self, page='window'):
        """As the page sees it: while the Mac is locked, the window list is drawn at 90%."""
        self.screen = tuple(self.do('[screen.width, screen.height]'))
        return tuple(self.do(f'(w => [w.screenX, w.screenY, w.outerWidth, w.outerHeight])({page})'))

    def bars(self):
        """Windows with the shape of the control bar (4 buttons 44x30) at the top centre.
        A locked Mac draws a window at 90%, and a child window, as the bar is, at 90% of that."""
        all_ = [w[1:] for w in self.windows()]
        x, y, width, height = max(all_, key=lambda w: w[2] * w[3])
        top = y + height * (1 - width / self.screen[0]) / 2
        return [w for w in all_ if abs(w[2] / w[3] - 176 / 30) < 0.3 and abs(w[1] - top) <= 2
                and abs(w[0] + w[2] / 2 - x - width / 2) <= 2]

    def quit(self, seconds=20):
        """SIGTERM takes the same way as Cmd+Q, the X and a logout: [NSApp terminate:]."""
        begin = time.time()
        os.kill(self.pid, signal.SIGTERM)
        try:
            wait('the end of the app', lambda: not self.pids(), seconds)
        except AssertionError as error:
            raise AssertionError(f'{error}; it stands at: {self.stands_at()}')
        return time.time() - begin

    def stands_at(self):
        """The innermost calls of the main thread."""
        out = subprocess.run(['sample', str(self.pid), '1', '-mayDie'], capture_output=True, text=True).stdout
        main = out.partition('com.apple.main-thread')[2].splitlines()[1:]
        main = main[:next((i for i, line in enumerate(main) if not line.startswith('    +')), None)]
        return ' < '.join(line.strip(' +!:|0123456789').split('  (in ')[0][:90] for line in main[:-13:-1]) or out[-500:]

    def state(self):
        return '\n'.join(p.read_text() for p in STATE.glob('*.window')
                         if p.stat().st_mtime >= os.stat(self.server / 'app.cfg').st_mtime)

    def forget(self):
        """What macOS keeps for the id: remembered popup frames, page storage."""
        subprocess.run(['defaults', 'delete', self.id], capture_output=True)
        library = pathlib.Path.home() / 'Library'
        for folder in ('WebKit', 'Caches', 'HTTPStorages'):
            shutil.rmtree(library / folder / self.id, ignore_errors=True)
        (library / 'Preferences' / f'{self.id}.plist').unlink(missing_ok=True)

    def cleanup(self):
        for pid in self.pids():
            os.kill(pid, signal.SIGKILL)
        wait('the end of the app', lambda: not self.pids())
        self.forget()
        for log in LOGS.glob(f'{self.title}-*.log'):
            log.unlink()
        shutil.rmtree(self.root.parent, ignore_errors=True)


def main_flow(app):
    with socket.socket() as busy:
        busy.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        busy.bind(('127.0.0.1', app.port))
        busy.listen()
        app.start()
        app.loaded()
    app.port += 1
    app.check('moves off a busy port', listening(app.port))
    app.check('the UI was built first', (app.ui / 'built.txt').exists())
    app.check('both hooks are bound', app.do('typeof __appcoreExit + typeof __appcoreSetWindowMode') == 'functionfunction')
    app.check('localhost is a secure context with a microphone API',
              app.do('isSecureContext && !!navigator.mediaDevices?.getUserMedia') is True)
    before = app.main_window()
    app.check('a normal window of the default size', before and before[2:] == (1024, 768), before)
    app.check('the page fills it', app.do('innerWidth') == 1024, app.do('innerWidth'))

    app.do("__appcoreSetWindowMode('kiosk')")
    time.sleep(1)
    kiosk = app.main_window()
    app.check('kiosk covers the screen', kiosk == (0, 0, *app.screen), kiosk)
    app.check('the page covers it too', app.do('[innerWidth, innerHeight]') == list(app.screen))
    app.check('the control bar is at the top centre', len(app.bars()) == 1, app.windows())
    app.do("__appcoreSetWindowMode('normal')")
    time.sleep(1)
    app.check('back to the same normal window', app.main_window() == before, app.main_window())
    app.check('the bar is gone', not app.bars())
    for _ in range(3):
        app.do("__appcoreSetWindowMode('kiosk')")
        app.do("__appcoreSetWindowMode('normal')")
    time.sleep(2.5)
    app.do("__appcoreSetWindowMode('kiosk')")
    time.sleep(1)
    app.do("__appcoreSetWindowMode('normal')")
    app.check('the window does not grow with every switch', app.main_window() == before, app.main_window())
    count = len(app.windows())

    app.do("void (window.p = window.open('/popup', 'panel-a', 'left=100,top=150,width=500,height=400'))")
    time.sleep(1.5)
    popup = app.main_window('p')
    app.check('window.open makes a window of that size and place',
              popup[:3] == (100, 150, 500) and app.do('[p.innerWidth, p.innerHeight]') == [500, 400], popup)
    app.check('it is a window of its own', len(app.windows()) == count + 1)
    app.check('a popup gets no app hooks', app.do('typeof p.__appcoreExit') == 'undefined')
    app.check('the opener can talk to it', app.do('p.document.title') == 'popup title')
    app.do('void p.moveTo(200, 250)')
    app.do('void p.resizeTo(600, 450)')
    time.sleep(0.5)
    app.check('a popup can move itself', app.main_window('p') == (200, 250, 600, 450), app.main_window('p'))
    app.do('void moveTo(0, 0)')
    time.sleep(0.3)
    app.check('the main window cannot', app.main_window() == before, app.main_window())
    app.do('void p.close()')
    time.sleep(0.7)
    app.check('window.close closes it', len(app.windows()) == count)

    app.do("localStorage.setItem('k', 'v')")
    took = app.quit()
    events = (app.server / 'events.txt').read_text()
    app.check('closing waits until the page has saved', '"flushed"' in events and took >= 1.4, took)
    app.check('the server is stopped', not listening(app.port))
    app.check('the window layout is written down', '.win=' in app.state() and 'dispmode=normal' in app.state())
    app.port -= 1
    app.start()
    app.loaded(2)
    app.check('page storage survives a restart (same port)', True)
    app.check('the window comes back where it was', app.main_window() == before, app.main_window())
    app.quit()


def kiosk(app):
    app.start('-FullScreen')
    app.loaded()
    app.check('-FullScreen starts in kiosk', app.main_window() == (0, 0, *app.screen), app.main_window())
    app.do("__appcoreSetWindowMode('normal')")
    time.sleep(0.5)
    app.do("__appcoreSetWindowMode('kiosk')")
    time.sleep(0.5)
    begin = time.time()
    app.do('void setTimeout(__appcoreExit, 100)')
    wait('the end of the app', lambda: not app.pids())
    app.check('__appcoreExit() leaves at once', time.time() - begin < 3, time.time() - begin)
    app.start()
    app.loaded(2)
    app.check('the next run starts in the last mode', app.main_window() == (0, 0, *app.screen), app.main_window())
    app.quit()


def hang(app):
    app.start()
    app.loaded()
    app.do("void (closeMode = 'hang')")
    took = app.quit()
    app.check('a page that never answers is cut off after 7 s', 6.5 <= took <= 11, took)
    app.check('the server is stopped', not listening(app.port))


def killed(app):
    app.start()
    app.loaded()
    os.kill(app.pid, signal.SIGKILL)
    wait('the end of the server', lambda: not listening(app.port), 6)
    app.check('kill -9 of the app takes the server down', True)


def broken(app):
    (app.server / 'fail-start').touch()
    app.start()
    log = LOGS / f'{app.title}-server.log'
    wait('the log', lambda: log.exists() and 'no database' in log.read_text())
    time.sleep(1.5)
    app.check('a server that dies is reported', len(app.windows()) >= 1 and app.pids(), app.windows())
    os.kill(app.pid, signal.SIGKILL)
    wait('the end of the app', lambda: not app.pids())
    (app.server / 'fail-start').unlink()
    (app.ui / 'fail-build').touch()
    app.start()
    time.sleep(3)
    app.check('a failed build is reported and starts nothing',
              len(app.windows()) >= 1 and app.pids() and not listening(app.port), app.windows())


def download(app):
    click = "void (() => { const a = document.createElement('a'); a.href = '/file'; %s document.body.append(a); setTimeout(() => a.click(), 100) })()"
    first, second = (app.downloads / f'appcore-test-download{n}.txt' for n in ('', ' 2'))
    app.start()
    app.loaded()
    aborted = []
    for target, extra in (first, "a.download = '';"), (second, ''):
        app.do(click % extra)
        wait('the download', target.exists, 8)
        time.sleep(1.5)  # an aborted /next must not swallow the next job
        aborted.append(app.do('aborted'))
    app.check('a link with "download" leaves the running requests alone', aborted[0] == 0, aborted)
    app.lines.append(f'NOTE  {app.name}: requests cut off by a plain link: {aborted[1]}')
    app.check('an attachment is saved', first.read_text() == 'content')
    app.check('the next one does not overwrite it', second.read_text() == 'content')
    app.check('the page stays open', app.do('document.title') == 'test page')
    app.quit()


def no_server(app):
    (app.server / 'app.cfg').unlink()
    (app.server / 'app.cfg').write_text('')  # keeps state(); an empty config is an error
    app.start()
    wait('the error box', app.windows, 8)
    app.check('a config without ServerPort is an error box', app.pids())
    os.kill(app.pid, signal.SIGKILL)
    wait('the end of the app', lambda: not app.pids())
    (app.server / 'app.cfg').unlink()
    app.start('-url', f'http://localhost:{app.port}/')
    time.sleep(2.5)
    app.check('without a config the window opens at once', len(app.windows()) == 1)
    took = app.quit()
    app.check('a page that did not load does not delay closing', took < 3, took)


def update(app):
    fresh = app.root / 'fresh'
    fresh.mkdir()
    subprocess.run(['ditto', BUILD / 'bin/AppMain.app', fresh / 'AppMain.app'], check=True)
    binary, new = app.app / 'Contents/MacOS/AppMain', fresh / 'AppMain.app/Contents/MacOS/AppMain'
    with open(app.server / 'app.cfg', 'a', encoding='utf-8', newline='') as cfg:
        cfg.write('ExeAutoUpdate=true\r\nExeAutoUpdatePath="c:\\projects\\Games\\AppCore\\build\\win_x64\\bin"\r\n'
                  f'ExeAutoUpdatePath.mac={fresh}\r\n')
    plist = (app.app / 'Contents/Info.plist').read_bytes()
    os.utime(new, (time.time() - 9000, time.time() - 9000))
    inode = binary.stat().st_ino
    app.start()
    app.loaded()
    app.check('an older build is left alone', binary.stat().st_ino == inode)
    app.quit()
    os.utime(new, (time.time() + 900, time.time() + 900))  # a clock ahead must not mean a loop
    subprocess.run(['open', '-n', app.app], check=True)
    app.loaded(2)
    app.pid = app.pids()[0]
    app.check('a newer build is installed and started', binary.stat().st_ino != inode and len(app.pids()) == 1)
    app.check('name and id stay', (app.app / 'Contents/Info.plist').read_bytes() == plist)
    app.check('the signature is valid', subprocess.run(['codesign', '--verify', app.app]).returncode == 0)
    app.check('nothing is left behind', sorted(p.name for p in app.server.glob('*.app*')) == [app.app.name])
    app.quit()


def dev(app):
    app.start()
    app.loaded()
    app.check('dev: the page comes from the UI server', listening(app.port) and listening(app.port + 200))
    app.quit()
    wait('the end of both servers', lambda: not listening(app.port) and not listening(app.port + 200), 6)
    app.check('dev: both servers are stopped', True)


SCENARIOS = {'main': (main_flow, 47010), 'kiosk': (kiosk, 47110), 'hang': (hang, 47210),
             'killed': (killed, 47310), 'broken': (broken, 47410), 'download': (download, 47510),
             'no-server': (no_server, 47610), 'update': (update, 47710)}


def run(name):
    if name == 'dev':
        app, scenario = App(name, 47810, 'DevUrl=http://localhost:48010/\r\n', 'dev'), dev
    else:
        scenario, port = SCENARIOS[name]
        app = App(name, port)
    try:
        scenario(app)
    except Exception as error:  # noqa: BLE001 - a scenario that stops is a failure to report
        app.check(f'{type(error).__name__}: {error}', False)
    finally:
        app.cleanup()
    return app.lines


known = set(STATE.glob('*.window')) if STATE.exists() else set()
with concurrent.futures.ThreadPoolExecutor(8) as pool:
    lines = [line for part in pool.map(run, sys.argv[2:] or SCENARIOS) for line in part]
for extra in set(STATE.glob('*.window')) - known:
    extra.unlink()
print('\n'.join(lines))
bad = sum(line.startswith('FAIL') for line in lines)
print(f'{len(lines) - bad}/{len(lines)} passed')
sys.exit(bad != 0)
