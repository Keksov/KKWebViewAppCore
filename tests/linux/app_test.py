"""End-to-end test of the built AppMain on Linux: real windows, real WebKit, a stand-in for bun.

    python3 app_test.py [scenario ...]

Every scenario has a virtual display (Xvfb) with a window manager (xfwm4) of its own, a home
folder of its own, and a copy of the app (deploy_to.sh) in a folder with a space and Cyrillic
letters in its path. With APPCORE_SHOTS=<folder> screenshots are left there."""
import concurrent.futures
import json
import os
import pathlib
import re
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import time
import urllib.request
import zlib

HERE = pathlib.Path(__file__).resolve().parent
SHARED = HERE.parent / 'unix'
BUILD = HERE.parent.parent / 'build' / 'linux_x86_64'
SHOTS = os.environ.get('APPCORE_SHOTS')
SCREEN = (1600, 1000)
QUIET = {'stdout': subprocess.DEVNULL, 'stderr': subprocess.DEVNULL}


def wait(what, probe, seconds=20):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        value = probe()
        if value:
            return value
        time.sleep(0.1)
    raise AssertionError(f'timed out: {what}')


def png(size, colour):
    def chunk(kind, data):
        return struct.pack('>I', len(data)) + kind + data + struct.pack('>I', zlib.crc32(kind + data))
    return (b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', size, size, 8, 2, 0, 0, 0)) +
            chunk(b'IDAT', zlib.compress((b'\0' + bytes(colour) * size) * size)) + chunk(b'IEND', b''))


def ico(images):
    """An .ico with PNG images inside, like the real ones: {size: colour}."""
    head, body = struct.pack('<HHH', 0, 1, len(images)), b''
    for size, colour in images.items():
        data = png(size, colour)
        head += struct.pack('<BBBBHHII', size % 256, size % 256, 0, 0, 1, 32, len(data),
                            6 + 16 * len(images) + len(body))
        body += data
    return head + body


def listening(port):
    with socket.socket() as s:
        s.settimeout(0.3)
        return s.connect_ex(('127.0.0.1', port)) == 0


class App:
    def __init__(self, name, port, config='', mode='prod'):
        self.name, self.port, self.lines = name, port, []
        self.root = pathlib.Path(tempfile.mkdtemp(prefix='appcore ')).resolve() / 'Проба'
        self.server, self.ui, self.home = self.root / 'server', self.root / 'ui', self.root / 'home'
        for folder in (self.server, self.ui, self.home):
            folder.mkdir(parents=True)
        self.downloads = self.home / 'Downloads'
        shutil.copy(SHARED / 'fake_bun.sh', self.server / 'bun')
        shutil.copy(SHARED / 'server.py', self.server)
        os.chmod(self.server / 'bun', 0o755)
        self.title = f'Проба {name}'
        (self.server / 'AppCore.ini').write_text(f'# test\r\nAppTitle={self.title}\r\n', 'utf-8')
        (self.server / 'AppCore.ico').write_bytes(ico({16: (0, 0, 250), 256: (250, 0, 0)}))
        # The way the real files look: Windows paths, CRLF.
        (self.server / 'app.cfg').write_text(
            f'# test\r\nMode={mode}\r\nBunExe=.\\bun.exe\r\nServerDir=.\r\nUiDir=..\\ui\r\n'
            f'ServerPort={port}\r\nBuildUi=true\r\nReadyTimeoutSec=20\r\n{config}', 'utf-8')
        self.env = {k: v for k, v in os.environ.items() if not k.startswith(('XDG_', 'DBUS_', 'WAYLAND_'))}
        self.env.update(HOME=str(self.home), GTK_THEME='Adwaita', NO_AT_BRIDGE='1', LC_ALL='C.UTF-8')
        self.services, self.process = [], None
        self.app = self.server / 'AppMain'

    def prepare(self):
        read, write = os.pipe()
        self.serve(['Xvfb', '-displayfd', str(write), '-screen', '0', '%dx%dx24' % SCREEN, '-nolisten', 'tcp'],
                   pass_fds=[write])
        os.close(write)
        with os.fdopen(read) as answer:
            self.env['DISPLAY'] = ':' + answer.readline().strip()
        bus = subprocess.Popen(['dbus-daemon', '--session', '--nofork', '--print-address'], env=self.env,
                               stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
        self.services.append(bus)
        self.env['DBUS_SESSION_BUS_ADDRESS'] = bus.stdout.readline().strip()
        self.serve(['xfwm4', '--compositor=off'])
        wait('the window manager', lambda: '_NET_SUPPORTING_WM_CHECK(WINDOW)' in self.x('xprop', '-root'), 15)
        self.x('xsetroot', '-solid', '#204060')
        subprocess.run([BUILD / 'deploy_to.sh', self.server], check=True, capture_output=True, env=self.env)

    def serve(self, command, **more):
        self.services.append(subprocess.Popen(command, env=self.env, **QUIET, **more))

    def x(self, *command):
        return subprocess.run(command, env=self.env, capture_output=True, text=True).stdout

    def check(self, what, ok, detail=''):
        self.lines.append(f'{"PASS" if ok else "FAIL"}  {self.name}: {what}' +
                          (f'   {detail}' if detail != '' and not ok else ''))

    def shot(self, name):
        if SHOTS:
            self.x('import', '-window', 'root', f'{SHOTS}/{self.name}-{name}.png')

    def pixel(self, x, y):
        return tuple(subprocess.run(['import', '-window', 'root', '-crop', f'1x1+{x}+{y}', '-depth', '8', 'rgb:-'],
                                    env=self.env, capture_output=True).stdout)

    def alive(self):
        return self.process.poll() is None

    def start(self, *args):
        self.process = subprocess.Popen([self.app, *args], env=self.env, cwd='/', **QUIET)

    def loaded(self, times=1):
        logs = [self.server / 'events.txt', self.ui / 'events.txt']  # the latter in dev mode
        wait('the page (or the app died)', lambda: not self.alive() or
             sum(log.read_text().count('"loaded"') for log in logs if log.exists()) >= times, 25)
        if not self.alive():
            raise AssertionError(f'the app died, code {self.process.returncode}')
        time.sleep(1.2)  # the splash goes away

    def do(self, js):
        request = urllib.request.Request(f'http://127.0.0.1:{self.port}/do', json.dumps(js).encode())
        with urllib.request.urlopen(request, timeout=20) as answer:
            return json.loads(answer.read())

    def windows(self):
        """Titled windows as the window manager lists them: (id, title)."""
        return [(line.split()[0], line.split(None, 3)[3]) for line in self.x('wmctrl', '-l').splitlines()
                if len(line.split(None, 3)) == 4]

    def frame(self, title=None):
        """The window with its frame, as X knows it: left, top, width, height."""
        window = next(w for w, t in self.windows() if t == (title or self.title))
        info = self.x('xwininfo', '-id', window)
        x, y, w, h = (int(re.search(f'{key}: *(-?\\d+)', info)[1])
                      for key in ('Absolute upper-left X', 'Absolute upper-left Y', 'Width', 'Height'))
        edge = re.search(r'= (\d+), (\d+), (\d+), (\d+)', self.x('xprop', '-id', window, '_NET_FRAME_EXTENTS'))
        left, right, top, bottom = (int(n) for n in edge.groups()) if edge else (0, 0, 0, 0)
        return (x - left, y - top, w + left + right, h + top + bottom)

    def drag(self, start, end):
        """Slowly, as a hand does: the window manager has to take the mouse over first."""
        self.x('xdotool', 'mousemove', *map(str, start), 'mousedown', '1', 'sleep', '0.4')
        for step in range(1, 5):
            at = [str(a + (b - a) * step // 4) for a, b in zip(start, end)]
            self.x('xdotool', 'mousemove', *at, 'sleep', '0.1')
        self.x('xdotool', 'mouseup', '1')

    def ended(self, seconds=20):
        begin = time.monotonic()
        wait('the end of the app', lambda: not self.alive(), seconds)
        return time.monotonic() - begin

    def close(self):
        """The X of the window: the window manager asks the program to close."""
        self.x('wmctrl', '-i', '-c', next(w for w, t in self.windows() if t == self.title))
        return self.ended()

    def state(self):
        path = self.server / 'AppCore.window'
        return path.read_text() if path.exists() else ''

    def cleanup(self):
        if self.process and self.alive():
            self.process.kill()
            self.process.wait()
        for service in reversed(self.services):
            service.terminate()
            service.wait()
        shutil.rmtree(self.root.parent, ignore_errors=True)


FULL = (0, 0, *SCREEN)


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
    before = app.frame()
    app.shot('normal')
    entry = next((app.home / '.local/share').glob('icons/hicolor/128x128/apps/*.png'), None)
    app.check('the menu entry has the big image of the icon', entry and subprocess.run(
        ['convert', entry, '-crop', '1x1+64+64', '-depth', '8', 'rgb:-'], capture_output=True).stdout == bytes((250, 0, 0)))
    title_bar = subprocess.run(['import', '-window', 'root', '-crop', f'30x24+{before[0] + 4}+{before[1] + 4}',
                                '-depth', '8', 'rgb:-'], env=app.env, capture_output=True).stdout
    app.check('the title bar has the icon', any(title_bar[i:i + 3] in (b'\xfa\0\0', b'\0\0\xfa')
                                                for i in range(0, len(title_bar), 3)))
    app.check('a normal window of the default size, centred',
              before[2:] == (1024, 768) and abs(before[0] - 288) <= 1 and abs(before[1] - 116) <= 1, before)
    app.check('the page fills it', app.do('innerWidth') in range(1000, 1025), app.do('innerWidth'))
    app.check('the page knows where it is', app.do('screenX') in range(before[0], before[0] + 10), app.do('screenX'))

    app.do("__appcoreSetWindowMode('kiosk')")
    time.sleep(1)
    app.shot('kiosk')
    app.check('kiosk covers the screen', app.frame() == FULL, app.frame())
    app.check('the page covers it too', app.do('[innerWidth, innerHeight]') == list(SCREEN))
    app.check('the control bar is at the top centre', app.pixel(716, 28) != app.pixel(600, 28), app.pixel(716, 28))
    app.do("__appcoreSetWindowMode('normal')")
    time.sleep(1)
    app.check('back to the same normal window', app.frame() == before, app.frame())
    for _ in range(3):
        app.do("__appcoreSetWindowMode('kiosk')")
        app.do("__appcoreSetWindowMode('normal')")
    time.sleep(2)
    app.do("__appcoreSetWindowMode('kiosk')")
    time.sleep(1)
    app.do("__appcoreSetWindowMode('normal')")
    time.sleep(1)
    app.check('the window does not grow with every switch', app.frame() == before, app.frame())
    count = len(app.windows())

    app.do("void (window.p = window.open('/popup', 'panel-a', 'left=100,top=150,width=500,height=400'))")
    time.sleep(1.5)
    app.shot('popup')
    popup = app.frame('popup title')
    app.check('window.open makes a window of that size and place',
              popup[:2] == (100, 150) and app.do('[p.innerWidth, p.innerHeight]') == [500, 400], popup)
    app.check('a popup gets no app hooks', app.do('typeof p.__appcoreExit') == 'undefined')
    app.do('void p.moveTo(200, 250)')
    app.do('void p.resizeTo(600, 450)')
    time.sleep(0.7)
    moved = app.frame('popup title')
    app.check('a popup can move itself', moved[:2] == (200, 250) and 600 <= moved[2] <= 612, moved)
    app.do('void moveTo(0, 0)')
    time.sleep(0.5)
    app.check('the main window cannot', app.frame() == before, app.frame())
    app.do('void p.close()')
    time.sleep(0.7)
    app.check('window.close closes it', len(app.windows()) == count, app.windows())
    app.do("void (window.p = window.open('/popup', 'panel-a', 'left=100,top=150,width=500,height=400'))")
    time.sleep(1.5)
    app.check('a named popup comes back where it was left', app.frame('popup title') == moved,
              (app.frame('popup title'), moved))

    app.do("localStorage.setItem('k', 'v')")
    app.do("document.cookie = 'c=1; max-age=9999'")
    took = app.close()
    events = (app.server / 'events.txt').read_text()
    app.check('closing waits until the page has saved', '"flushed"' in events and took >= 1.4, took)
    app.check('it ends with code 0', app.process.returncode == 0, app.process.returncode)
    app.check('the server is stopped', not listening(app.port))
    app.check('the window layout is written down', '.win=' in app.state() and 'dispmode=normal' in app.state(), app.state())
    with socket.socket() as busy:  # the same port again: page storage belongs to it
        busy.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        busy.bind(('127.0.0.1', app.port - 1))
        busy.listen()
        app.start()
        app.loaded(2)
    app.check('page storage and cookies survive a restart',
              app.do("localStorage.getItem('k') + document.cookie") == 'vc=1', app.do("localStorage.getItem('k') + document.cookie"))
    app.check('the window comes back where it was', app.frame() == before, app.frame())
    app.process.send_signal(signal.SIGTERM)
    app.check('SIGTERM lets the page save too', app.ended() >= 1.4 and
              (app.server / 'events.txt').read_text().count('"flushed"') == 2)


def kiosk(app):
    app.start('-FullScreen')
    app.loaded()
    app.check('-FullScreen starts in kiosk', app.frame() == FULL, app.frame())
    app.x('xdotool', 'mousemove', '800', '15')
    time.sleep(0.6)
    app.shot('bar')
    app.check('the bar turns opaque under the mouse', app.pixel(716, 28) == (237, 237, 237), app.pixel(716, 28))
    # Buttons of 44: move 712.., minimize 756.., fullscreen 800.., close 844..
    app.x('xdotool', 'mousemove', '822', '15', 'click', '1')
    time.sleep(1)
    app.shot('restored')
    small = app.frame()
    app.check('its button restores the window to 70%', small == (240, 150, 1120, 700), small)
    app.drag((734, 165), (634, 115))
    time.sleep(1)
    app.check('the move button drags it', app.frame() == (140, 100, 1120, 700), app.frame())
    app.drag((1258, 798), (1358, 848))
    time.sleep(1)
    app.check('the corner resizes it', app.frame() == (140, 100, 1220, 750), app.frame())
    app.x('xdotool', 'mousemove', '772', '115', 'click', '1')
    time.sleep(1)
    app.check('the button goes back to fullscreen', app.frame() == FULL, app.frame())
    app.x('xdotool', 'mousemove', '822', '15', 'keydown', 'ctrl', 'click', '1', 'keyup', 'ctrl')
    time.sleep(1)
    app.check('with Ctrl it gives the normal window', app.frame()[2:] == (1024, 768), app.frame())
    app.x('xdotool', 'mousemove', '800', '600', 'click', '1', 'key', 'F11')
    time.sleep(1)
    app.check('F11 switches to kiosk', app.frame() == FULL, app.frame())
    app.do("void addEventListener('keydown', e => { window.key = e.key; if (e.key === 'F11') e.preventDefault() })")
    app.x('xdotool', 'key', 'F11')
    time.sleep(1)
    app.check('a page that takes F11 keeps it', app.frame() == FULL and app.do('window.key') == 'F11', app.do('window.key'))
    wide = app.do('innerWidth')
    app.x('xdotool', 'key', 'ctrl+minus')
    time.sleep(0.5)
    app.check('Ctrl+minus zooms the page', app.do('innerWidth') > wide)
    app.x('xdotool', 'key', 'ctrl+0')
    app.x('xdotool', 'mousemove', '866', '15', 'click', '1')
    app.check('the X of the bar lets the page save', app.ended() >= 1.2)
    app.start()
    app.loaded(2)
    app.check('the next run starts in the last mode', app.frame() == FULL, app.frame())
    begin = time.monotonic()
    app.do('void setTimeout(__appcoreExit, 100)')
    app.ended()
    app.check('__appcoreExit() leaves at once', time.monotonic() - begin < 3, time.monotonic() - begin)


def zoomed(app):
    app.start()
    app.loaded()
    before = app.frame()
    window = app.windows()[0][0]
    app.x('wmctrl', '-i', '-r', window, '-b', 'add,maximized_vert,maximized_horz')
    time.sleep(1)
    big = app.frame()
    app.check('the window manager maximizes it', big[2] >= 1590, big)
    app.do("__appcoreSetWindowMode('kiosk')")
    time.sleep(1)
    app.check('kiosk from there', app.frame() == FULL, app.frame())
    app.do("__appcoreSetWindowMode('normal')")
    time.sleep(1)
    app.check('and back to maximized', app.frame() == big, app.frame())
    app.close()
    app.start()
    app.loaded(2)
    app.check('it starts maximized', app.frame() == big, app.frame())
    app.x('wmctrl', '-i', '-r', app.windows()[0][0], '-b', 'remove,maximized_vert,maximized_horz')
    time.sleep(1)
    app.check('and restores to the old place', app.frame() == before, app.frame())
    app.x('xrandr', '--output', 'screen', '--mode', '1024x768')
    time.sleep(1.5)
    now = app.do('[screen.width, screen.height]')
    x, y, w, h = app.frame()
    if now == [1024, 768]:
        app.check('a smaller display pulls the window into view', x >= 0 and y >= 0 and x + w <= 1024 and y + h <= 768, app.frame())
    else:
        app.lines.append(f'NOTE  {app.name}: this Xvfb cannot change its size, not checked')
    app.close()


def hang(app):
    app.start()
    app.loaded()
    app.do("void (closeMode = 'hang')")
    took = app.close()
    app.check('a page that never answers is cut off after 7 s', 6.5 <= took <= 11, took)
    app.check('the server is stopped', not listening(app.port))


def killed(app):
    app.start()
    app.loaded()
    app.process.kill()
    app.process.wait()
    wait('the end of the server', lambda: not listening(app.port), 6)
    app.check('kill -9 of the app takes the server down', True)
    app.start()
    app.loaded(2)
    app.services[0].kill()  # the display goes, as at the end of a session
    wait('the end of the server', lambda: not listening(app.port), 6)
    app.check('the end of the display takes both down', not app.alive() or app.ended(3) < 3)


def broken(app):
    (app.server / 'fail-start').touch()
    app.start()
    log = app.home / f'.local/state/AppCore/{app.title}-server.log'
    wait('the log', lambda: log.exists() and 'no database' in log.read_text())
    time.sleep(1.5)
    app.shot('dead-server')
    app.check('a server that dies is reported', len(app.windows()) == 1 and app.alive(), app.windows())
    app.x('xdotool', 'key', 'Return')
    app.ended(5)
    app.check('and the app ends with code 1', app.process.returncode == 1, app.process.returncode)
    (app.server / 'fail-start').unlink()
    (app.ui / 'fail-build').touch()
    app.start()
    time.sleep(4)
    app.check('a failed build is reported and starts nothing',
              len(app.windows()) == 1 and app.alive() and not listening(app.port), app.windows())


def download(app):
    click = ("void (() => { const a = document.createElement('a'); a.href = '/file'; %s "
             "document.body.append(a); setTimeout(() => a.click(), 100) })()")
    first, second = (app.downloads / f'appcore-test-download{n}.txt' for n in ('', ' 2'))
    app.start()
    app.loaded()
    for target, extra in (first, "a.download = '';"), (second, ''):
        app.do(click % extra)
        wait('the download', target.exists, 8)
        time.sleep(1.5)
    app.shot('toast')
    app.check('an attachment is saved', first.read_text() == 'content')
    app.check('the next one does not overwrite it', second.read_text() == 'content')
    app.check('the page stays open', app.do('document.title') == 'test page')
    app.close()


def no_server(app):
    (app.server / 'app.cfg').write_text('')
    app.start()
    wait('the error box', app.windows, 8)
    app.check('a config without ServerPort is an error box', app.alive())
    app.process.kill()
    app.process.wait()
    (app.server / 'app.cfg').unlink()
    app.start('-url', f'http://localhost:{app.port}/')
    time.sleep(2.5)
    app.shot('no-page')
    app.check('without a config the window opens at once', len(app.windows()) == 1)
    took = app.close()
    app.check('a page that did not load does not delay closing', took < 3, took)
    env = {k: v for k, v in app.env.items() if k != 'DISPLAY'}
    out = subprocess.run([app.app], env=env, capture_output=True, text=True, timeout=10)
    app.check('without a display it says so', out.returncode == 1 and 'DISPLAY' in out.stderr, out)


def update(app):
    fresh = app.root / 'fresh'
    fresh.mkdir()
    new = fresh / 'AppMain'
    shutil.copy(BUILD / 'bin/AppMain', new)
    with open(app.server / 'app.cfg', 'a', encoding='utf-8', newline='') as cfg:
        cfg.write('ExeAutoUpdate=true\r\nExeAutoUpdatePath="c:\\projects\\Games\\AppCore\\build\\win_x64\\bin"\r\n'
                  f'ExeAutoUpdatePath.linux={fresh}\r\n')
    os.utime(new, (time.time() - 9000, time.time() - 9000))
    inode = app.app.stat().st_ino
    app.start()
    app.loaded()
    app.check('an older build is left alone', app.app.stat().st_ino == inode)
    app.close()
    os.utime(new, (time.time() + 900, time.time() + 900))  # a clock ahead must not mean a loop
    app.start()
    app.loaded(2)
    app.check('a newer build is installed and started', app.app.stat().st_ino != inode and app.alive())
    app.check('nothing is left behind', sorted(p.name for p in app.server.glob('AppMain*')) == ['AppMain'])
    app.close()


def dev(app):
    """The terminal is whatever the machine has (xfce4-terminal, xterm)."""
    app.start()
    app.loaded()
    app.shot('dev')
    app.check('dev: the page comes from the UI server', listening(app.port) and listening(app.port + 200))
    app.close()
    wait('the end of both servers', lambda: not listening(app.port) and not listening(app.port + 200), 6)
    app.check('dev: both servers are stopped', True)


SCENARIOS = {'main': (main_flow, 47010), 'kiosk': (kiosk, 47110), 'hang': (hang, 47210),
             'killed': (killed, 47310), 'broken': (broken, 47410), 'download': (download, 47510),
             'no-server': (no_server, 47610), 'update': (update, 47710), 'dev': (dev, 47810),
             'zoomed': (zoomed, 48110)}


def run(name):
    scenario, port = SCENARIOS[name]
    app = App(name, port, 'DevUrl=http://localhost:48010/\r\n', 'dev') if name == 'dev' else App(name, port)
    try:
        app.prepare()
        scenario(app)
    except Exception as error:  # noqa: BLE001 - a scenario that stops is a failure to report
        app.shot('error')
        app.check(f'{type(error).__name__}: {error}', False)
    finally:
        app.cleanup()
    return app.lines


if __name__ == '__main__':
    with concurrent.futures.ThreadPoolExecutor(int(os.environ.get('APPCORE_JOBS', '5'))) as pool:
        lines = [line for part in pool.map(run, sys.argv[1:] or SCENARIOS) for line in part]
    print('\n'.join(lines))
    bad = sum(line.startswith('FAIL') for line in lines)
    print(f'{len(lines) - bad}/{len(lines)} passed')
    sys.exit(bad != 0)
