"""A local WebDAV server for backup tests: MKCOL, PUT, GET, DELETE and PROPFIND (Depth 0 or 1), stored as files.

Every request needs a Basic Authorization header; with a third argument USER:PASSWORD it must match, otherwise any
user and password pass. Paths outside DIRECTORY are refused, and so is PROPFIND with Depth: infinity, as Nextcloud
and most servers refuse it. Usage: python3 scripts/fake-webdav.py PORT DIRECTORY [USER:PASSWORD]
"""
import base64
import os
import shutil
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import quote, unquote, urlparse
from xml.sax.saxutils import escape

ROOT = os.path.realpath(sys.argv[2])
CREDENTIALS = sys.argv[3] if len(sys.argv) > 3 else None


class Folder(BaseHTTPRequestHandler):
    # Keep-alive, as real servers do; every reply sends a Content-Length.
    protocol_version = "HTTP/1.1"

    def _reply(self, status, body=b"", content_type=None, headers=None):
        self.send_response(status)
        if content_type:
            self.send_header("Content-Type", content_type)
        for name, value in (headers or {}).items():
            self.send_header(name, value)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if body and self.command != "HEAD":
            self.wfile.write(body)

    def _body(self):
        return self.rfile.read(int(self.headers.get("Content-Length", 0) or 0))

    def _authorized(self):
        header = self.headers.get("Authorization", "")
        try:
            user, _, password = base64.b64decode(header[6:]).decode().partition(":") if header.startswith("Basic ") else ("", "", "")
        except ValueError:
            user, password = "", ""
        if not user or (CREDENTIALS is not None and f"{user}:{password}" != CREDENTIALS):
            self._reply(401, headers={"WWW-Authenticate": 'Basic realm="fake-webdav"'})
            return False
        return True

    def _path(self):
        """The request's file path inside ROOT, or None (after replying 403) for anything outside it."""
        raw = unquote(urlparse(self.path).path)
        if ".." in raw.split("/"):
            self._reply(403)
            return None
        path = os.path.realpath(os.path.join(ROOT, raw.lstrip("/")))
        if path != ROOT and not path.startswith(ROOT + os.sep):
            self._reply(403)
            return None
        return path

    def _start(self):
        """Reads the body (so the connection stays in step) and checks the request; the path, or None."""
        body = self._body()
        if not self._authorized():
            return None, body
        return self._path(), body

    def do_MKCOL(self):
        path, body = self._start()
        if path is None:
            return
        if body:
            self._reply(415)
        elif os.path.exists(path):
            self._reply(405)
        elif not os.path.isdir(os.path.dirname(path)):
            self._reply(409)
        else:
            os.mkdir(path)
            self._reply(201)

    def do_PUT(self):
        path, body = self._start()
        if path is None:
            return
        if os.path.isdir(path):
            self._reply(405)
            return
        if not os.path.isdir(os.path.dirname(path)):
            self._reply(409)
            return
        existed = os.path.exists(path)
        with open(path, "wb") as f:
            f.write(body)
        self._reply(204 if existed else 201)

    def do_GET(self):
        path, _ = self._start()
        if path is None:
            return
        if os.path.isdir(path):
            self._reply(405)
        elif not os.path.isfile(path):
            self._reply(404)
        else:
            with open(path, "rb") as f:
                self._reply(200, f.read(), "application/octet-stream")

    def do_DELETE(self):
        path, _ = self._start()
        if path is None:
            return
        if path == ROOT:
            self._reply(403)
        elif os.path.isdir(path):
            shutil.rmtree(path)
            self._reply(204)
        elif os.path.isfile(path):
            os.remove(path)
            self._reply(204)
        else:
            self._reply(404)

    def do_PROPFIND(self):
        path, _ = self._start()
        if path is None:
            return
        depth = self.headers.get("Depth", "infinity")
        if depth not in ("0", "1"):
            self._reply(403, b"propfind-finite-depth", "text/plain")
            return
        if not os.path.exists(path):
            self._reply(404)
            return
        entries = [path]
        if depth == "1" and os.path.isdir(path):
            entries += [os.path.join(path, name) for name in sorted(os.listdir(path))]
        xml = '<?xml version="1.0" encoding="utf-8"?><D:multistatus xmlns:D="DAV:">'
        for entry in entries:
            folder = os.path.isdir(entry)
            href = "/" + os.path.relpath(entry, ROOT).replace(os.sep, "/") if entry != ROOT else "/"
            if folder and not href.endswith("/"):
                href += "/"
            props = "<D:resourcetype><D:collection/></D:resourcetype>" if folder else (
                f"<D:resourcetype/><D:getcontentlength>{os.path.getsize(entry)}</D:getcontentlength>")
            xml += (f"<D:response><D:href>{escape(quote(href))}</D:href><D:propstat><D:prop>{props}</D:prop>"
                    "<D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>")
        xml += "</D:multistatus>"
        self._reply(207, xml.encode(), "application/xml; charset=utf-8")

    def log_message(self, *args):
        pass


os.makedirs(ROOT, exist_ok=True)
ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), Folder).serve_forever()
