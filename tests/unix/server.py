"""The backend of the end-to-end test. The page it serves runs whatever the test puts into
/do and posts the result back, so the test drives the app from the inside."""
import http.server
import json
import os
import queue
import threading

PAGE = """<!doctype html><meta charset=utf-8><title>test page</title><body>ok<script>
const post = (path, value) => fetch(path, {method: 'POST', body: JSON.stringify(value)})
window.closeMode = 'flush'
window.aborted = 0
window.__appcoreRequestExit = () => {
  if (closeMode === 'hang') return
  setTimeout(async () => { await post('/event', 'flushed'); window.__appcoreExit() }, 1500)
}
;(async () => {
  await post('/event', 'loaded')
  for (;;) {
    let job
    try { job = await (await fetch('/next')).json() } catch (e) { aborted++ }
    if (!job) continue
    let value
    try { value = await (0, eval)('(async () => (' + job + '))()') } catch (e) { value = 'error: ' + e }
    await post('/result', value === undefined ? null : value)
  }
})()
</script>"""
jobs, results, events = queue.Queue(), queue.Queue(), []


class Handler(http.server.BaseHTTPRequestHandler):
    def reply(self, body, kind='application/json', extra=()):
        data = body.encode()
        self.send_response(200)
        self.send_header('Content-Type', kind)
        self.send_header('Content-Length', str(len(data)))
        for name, value in extra:
            self.send_header(name, value)
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path == '/next':
            try:
                self.reply(json.dumps(jobs.get(timeout=1)))
            except queue.Empty:
                self.reply('null')
        elif self.path == '/events':
            self.reply(json.dumps(events))
        elif self.path == '/popup':
            self.reply('<!doctype html><title>popup title</title>popup', 'text/html')
        elif self.path == '/file':
            self.reply('content', 'text/plain',
                       [('Content-Disposition', 'attachment; filename="appcore-test-download.txt"')])
        else:
            self.reply(PAGE, 'text/html')

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        if self.path == '/do':
            jobs.put(body)
            try:
                self.reply(json.dumps(results.get(timeout=15)))
            except queue.Empty:
                self.reply('"error: no answer"')
            return
        if self.path == '/result':
            results.put(body)
        else:
            events.append(body)
            with open('events.txt', 'a') as out:
                out.write(json.dumps(body) + '\n')
        self.reply('null')

    def log_message(self, *args):
        pass


class Server(http.server.ThreadingHTTPServer):
    daemon_threads = True


Server(('127.0.0.1', int(os.environ['PORT'])), Handler).serve_forever()
