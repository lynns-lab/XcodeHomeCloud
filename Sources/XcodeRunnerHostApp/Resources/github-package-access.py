"""Serve Git upload-pack for the coordinator's GitHub App over authenticated loopback HTTP."""
import base64
import hmac
import http.client
import http.server
import json
import os
import queue
from pathlib import Path
import re
import secrets
import select
import shlex
import signal
import subprocess
import sys
import tempfile
import threading
from urllib.parse import urlsplit

REPOSITORY = re.compile(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+")
GIT_PATH = re.compile(r"/([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+?)(?:\.git)?/(info/refs|git-upload-pack)")


def valid_repository(name):
    return REPOSITORY.fullmatch(name) is not None and all(part not in (".", "..") for part in name.split("/"))


def request_body(stream, remaining):
    while remaining:
        chunk = stream.read(min(remaining, 65536))
        if not chunk:
            raise ConnectionError("Incomplete upload-pack request.")
        remaining -= len(chunk)
        yield chunk


def chunked_body(stream):
    while True:
        line = stream.readline(8193)
        if len(line) > 8192 or not line.endswith(b"\r\n"):
            raise ValueError("Invalid chunk header.")
        size, _, _ = line[:-2].partition(b";")
        if not re.fullmatch(rb"[a-fA-F0-9]+", size):
            raise ValueError("Invalid chunk size.")
        length = int(size, 16)
        if not length:
            # Git does not send trailer fields.
            if stream.readline(3) != b"\r\n":
                raise ValueError("Unexpected upload-pack trailer.")
            return
        yield from request_body(stream, length)
        if stream.read(2) != b"\r\n":
            raise ValueError("Invalid chunk terminator.")


class Packages(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_GET(self):
        self.serve_git()

    def do_POST(self):
        self.serve_git()

    def serve_git(self):
        if not hmac.compare_digest(self.headers.get("Authorization", "").encode(), self.server.authorization.encode()):
            self.send_error(401)
            return
        url = urlsplit(self.path)
        match = GIT_PATH.fullmatch(url.path)
        if (not match or not valid_repository(match[1]) or url.netloc or url.scheme
                or not self.path.startswith("/") or self.path.startswith("//")):
            self.send_error(404)
            return
        discovery = self.command == "GET"
        if ((discovery and (match[2] != "info/refs" or url.query != "service=git-upload-pack")) or
                (not discovery and (match[2] != "git-upload-pack" or url.query))):
            self.send_error(403)
            return
        headers = {}
        if self.headers.get("Git-Protocol") == "version=2":
            headers["Git-Protocol"] = "version=2"
        body = None
        if not discovery:
            if self.headers.get("Content-Type") != "application/x-git-upload-pack-request":
                self.send_error(415)
                return
            encoding = self.headers.get("Transfer-Encoding", "").lower()
            if encoding == "chunked" and "Content-Length" not in self.headers:
                body = chunked_body(self.rfile)
            elif encoding:
                self.send_error(400)
                return
            else:
                try:
                    count = int(self.headers["Content-Length"])
                except (TypeError, ValueError):
                    self.send_error(411)
                    return
                if count < 0:
                    self.send_error(400)
                    return
                body = request_body(self.rfile, count)
                headers["Content-Length"] = str(count)
            headers["Content-Type"] = "application/x-git-upload-pack-request"
            if self.headers.get("Content-Encoding") == "gzip":
                headers["Content-Encoding"] = "gzip"
        if self.server.coordinator is not None:
            self.fetch_from_coordinator(match[1], discovery, headers, body)
            return
        # Only the signed app answers this private pipe. Jobs receive the Git response.
        with self.server.credential_lock:
            print("credential", file=sys.stderr, flush=True)
            token = self.server.credentials.get()
        if token:
            headers["Authorization"] = "Basic " + base64.b64encode(("x-access-token:" + token).encode()).decode()
        upstream = http.client.HTTPSConnection("github.com", timeout=120)
        try:
            path = "/" + match[1] + ".git/" + match[2]
            upstream.request(self.command, path + ("?" + url.query if discovery else ""), body=body, headers=headers)
            response = upstream.getresponse()
            self.send_git_response(response.status, response.getheader("Content-Type"), response.length,
                                   iter(lambda: response.read1(65536), b""), response.getheader("Cache-Control"))
        finally:
            upstream.close()

    def fetch_from_coordinator(self, repository, discovery, headers, body):
        request = {"repository": repository, "operation": "refs" if discovery else "uploadPack",
                   "protocolV2": "Git-Protocol" in headers, "gzip": "Content-Encoding" in headers}
        command = [self.server.app, "--fetch-package", json.dumps(request),
                   "--package-coordinator", self.server.coordinator, "--package-root", str(self.server.host_root)]
        self.connection.settimeout(120)
        with tempfile.TemporaryFile() as errors, subprocess.Popen(
            command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=errors
        ) as child:
            try:
                if body is not None:
                    for chunk in body:
                        child.stdin.write(chunk)
                child.stdin.close()
            except BrokenPipeError:
                pass
            first = child.stdout.readline()
            if not first:
                child.wait()
                errors.seek(0)
                reason = next((line for line in errors if line.startswith(b"Error: ")),
                              b"The coordinator could not fetch this repository.\n")
                if discovery:
                    self.send_git_response(502, "text/plain; charset=utf-8", len(reason), [reason])
                else:
                    # Git reads the upload-pack protocol for POST errors. A pkt-line is at most 65520 bytes.
                    error = b"ERR " + reason.removeprefix(b"Error: ").rstrip()[:65511] + b"\n"
                    packet = f"{len(error) + 4:04x}".encode() + error
                    self.send_git_response(200, "application/x-git-upload-pack-result", len(packet), [packet])
                return
            metadata = json.loads(first)

            def chunks():
                while data := child.stdout.read1(65536):
                    yield data
                if child.wait() != 0:
                    raise ConnectionError("The coordinator did not finish the package response.")

            try:
                self.send_git_response(metadata["status"], metadata.get("contentType"), metadata.get("length"), chunks())
            finally:
                child.stdout.close()

    def send_git_response(self, status, content_type, length, chunks, cache_control=None):
        chunked = length is None and self.request_version == "HTTP/1.1" and status not in (204, 304)
        self.protocol_version = self.request_version
        self.close_connection = True
        self.send_response(status)
        self.send_header("Connection", "close")
        if content_type:
            self.send_header("Content-Type", content_type)
        if cache_control:
            self.send_header("Cache-Control", cache_control)
        if length is not None:
            self.send_header("Content-Length", str(length))
        elif chunked:
            self.send_header("Transfer-Encoding", "chunked")
        self.end_headers()
        for data in chunks:
            if chunked:
                self.wfile.write(f"{len(data):x}\r\n".encode())
            self.wfile.write(data)
            if chunked:
                self.wfile.write(b"\r\n")
        if chunked:
            self.wfile.write(b"0\r\n\r\n")


def write_atomic(path, content):
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as out:
        out.write(content)
    os.replace(out.name, path)


def install_transport(config, native_dir):
    helpers = config.parent / "package-git-core"
    helpers.mkdir(exist_ok=True)
    # Git prepends --exec-path to PATH and starts nested commands as "git <command>".
    # Resolve executables with the job's PATH and DEVELOPER_DIR, including when a step switches Xcode.
    adapter = shlex.join(["/usr/bin/python3", "-I", str(Path(__file__).resolve()), "--remote", str(config)])
    launcher = helpers / ".dispatch"
    with tempfile.NamedTemporaryFile(mode="w", dir=helpers, delete=False) as out:
        out.write(f'''#!/bin/sh
helpers={shlex.quote(str(helpers))}
front={shlex.quote(str(config.parent / "package-git-bin"))}
remaining=$PATH:
path=
git=
while [ -n "$remaining" ]; do
    dir=${{remaining%%:*}}
    remaining=${{remaining#*:}}
    case "$dir" in "$front"|"$helpers") continue ;; esac
    path=$path$dir:
    # A job can link this launcher into a directory it needs for other commands.
    candidate=${{dir:-.}}/git
    if [ -z "$git" ] && [ -f "$candidate" ] && [ -x "$candidate" ] && ! [ "$candidate" -ef "$0" ]; then
        git=$candidate
    fi
done
export PATH=${{path%:}}
git=${{git:-/usr/bin/git}}
tool=${{0##*/}}
if [ "$tool" = git ] && [ "$GIT_EXEC_PATH" != "$helpers" ]; then exec "$git" "$@"; fi
native=$(unset GIT_EXEC_PATH; "$git" --exec-path) || exit
export PATH="$native:$PATH"
if [ "$tool" = git ]; then
    if [ "$#" = 1 ] && [ "$1" = --exec-path ]; then printf '%s\\n' "$native"; exit; fi
    exec "$git" "$@"
fi
if [ "$tool" = git-remote-https ]; then exec {adapter} "$native/$tool" "$@"; fi
exec "$native/$tool" "$@"
''')
        os.fchmod(out.fileno(), 0o700)
    os.replace(out.name, launcher)
    # Shell Git invocations keep the whole selected installation on their search path,
    # including third-party commands installed after this relay started.
    front = config.parent / "package-git-bin"
    front.mkdir(exist_ok=True)
    if not (front / "git").is_symlink():
        (front / "git").symlink_to(launcher)

    for tool in native_dir.iterdir():
        # Non-executable git-sh-* files and mergetools can be sourced by their full path.
        target = launcher if tool.is_file() and os.access(tool, os.X_OK) else tool
        link = helpers / tool.name
        if not link.is_symlink() or link.readlink() != target:
            link.unlink(missing_ok=True)
            link.symlink_to(target)


def publish(config, port, authorization, managed):
    origin = f"http://127.0.0.1:{port}/"
    write_atomic(config.with_suffix(".json"), json.dumps({"origin": origin, "port": port, "authorization": authorization, "managed": managed}))
    write_atomic(config, f'[http "{origin}"]\n    extraHeader = Authorization: {authorization}\n    proxy =\n    followRedirects = false\n')


def copy_stream(source, destination):
    while data := source.read1(65536):
        destination.write(data)
        destination.flush()


def watch_transport_owner():
    # Git can still prompt on /dev/tty with pipes on its standard streams.
    # Leave terminal-backed traffic in the caller's process group.
    try:
        terminal = os.open("/dev/tty", os.O_RDONLY | os.O_NOCTTY)
    except OSError:
        pass
    else:
        os.close(terminal)
        return

    parent = os.getppid()
    # Keep the request relay, native transport, and its children in a group this
    # adapter can stop without signaling the calling Git or unrelated jobs.
    if os.getpgrp() != os.getpid():
        os.setpgid(0, 0)
    group = os.getpgrp()

    def stop(*_):
        os.killpg(group, signal.SIGKILL)

    signal.signal(signal.SIGINT, stop)
    signal.signal(signal.SIGTERM, stop)

    # SwiftPM gives Git a separate group. The Git parent can stay alive waiting
    # for the adapter after xcodebuild dies, so watch the build as well.
    processes = {}
    try:
        rows = subprocess.check_output(["/bin/ps", "-axww", "-o", "pid=,ppid=,comm="], stderr=subprocess.DEVNULL)
    except (OSError, subprocess.CalledProcessError):
        # Sandboxed steps can use Git even when they cannot enumerate processes.
        rows = b""
    for line in rows.split(b"\n"):
        if not line:
            continue
        pid, upstream, *command = line.split(None, 2)
        processes[int(pid)] = int(upstream), os.path.basename(command[0]) if command else b""
    owners = {parent}
    if supervisor := os.environ.get("XCODE_RUNNER_BUILD_SUPERVISOR_PID"):
        owners.add(int(supervisor))
    ancestor = parent
    while ancestor > 1 and ancestor in processes:
        upstream, name = processes[ancestor]
        if name in (b"xcodebuild", b"Runner.Worker"):
            owners.add(ancestor)
        ancestor = upstream
    if parent == 1 or os.getppid() != parent:
        stop()

    queue = select.kqueue()
    try:
        queue.control([select.kevent(pid, filter=select.KQ_FILTER_PROC, flags=select.KQ_EV_ADD,
                                     fflags=select.KQ_NOTE_EXIT) for pid in owners], 0)
    except ProcessLookupError:
        stop()

    def wait_for_exit():
        queue.control(None, 1)
        stop()

    threading.Thread(target=wait_for_exit, daemon=True).start()


def finish_transport(child):
    # Git can keep its request descriptor open until the transport exits.
    with subprocess.Popen(["/bin/cat"], stdout=child.stdin) as requests:
        child.stdin.close()
        try:
            copy_stream(child.stdout, sys.stdout.buffer)
            return child.wait()
        finally:
            if requests.poll() is None:
                requests.terminate()


def resume_transport(arguments, setup, command, env=None):
    with subprocess.Popen(arguments, stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=env) as child:
        for option in setup:
            child.stdin.write(option)
            child.stdin.flush()
            while reply := child.stdout.readline():
                if option != b"capabilities\n" or reply == b"\n":
                    break
        child.stdin.write(command)
        child.stdin.flush()
        return finish_transport(child)


def remote(config, native, *arguments):
    direct = [native, *arguments]
    if len(arguments) != 2:
        os.execv(native, direct)
    name, url = arguments
    parsed = urlsplit(url)
    repository = parsed.path.removeprefix("/").removesuffix("/").removesuffix(".git")
    if (parsed.scheme != "https" or parsed.netloc.lower() not in ("github.com", "github.com:443") or parsed.query
            or parsed.fragment or not valid_repository(repository) or not config.is_file()):
        os.execv(native, direct)

    watch_transport_owner()
    # Keep Git's capabilities and option replies. Only a read that fails before its first
    # response can be retried. Pushes and established pack streams run to completion once.
    commands = os.fdopen(sys.stdin.fileno(), "rb", buffering=0, closefd=False)
    setup = []
    pending = bytearray()
    lock = threading.Lock()
    discovery = ["git", "--exec-path=" + str(Path(native).parent)]
    # A CI job may supply its own token through an explicit askpass program.
    if not os.environ.get("GIT_ASKPASS") and subprocess.run(
        [*discovery, "config", "--get", "core.askPass"], stdout=subprocess.DEVNULL
    ).returncode:
        discovery += ["-c", "credential.interactive=false"]
    discovery += ["remote-https", name, url]
    with subprocess.Popen(discovery, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          env={**os.environ, "LC_ALL": "C", "GIT_TERMINAL_PROMPT": "0", "GCM_INTERACTIVE": "never"}) as child:
        def forward_errors():
            while data := child.stderr.read1(65536):
                with lock:
                    if pending is None:
                        sys.stderr.buffer.write(data)
                        sys.stderr.buffer.flush()
                    else:
                        pending.extend(data)

        reader = threading.Thread(target=forward_errors)
        reader.start()
        while command := commands.readline():
            if not (command.startswith(b"option ") or command in (b"capabilities\n", b"list\n", b"stateless-connect git-upload-pack\n")):
                # A push (including an explicit push URL) keeps its normal credential interaction.
                child.stdin.close()
                child.wait()
                reader.join()
                return resume_transport(direct, setup, command)
            child.stdin.write(command)
            child.stdin.flush()
            if command == b"capabilities\n" or command.startswith(b"option "):
                setup.append(command)
                while line := child.stdout.readline():
                    sys.stdout.buffer.write(line)
                    if command != b"capabilities\n" or line == b"\n":
                        break
                sys.stdout.buffer.flush()
                if line:
                    continue
            else:
                first = child.stdout.readline()
                if first:
                    sys.stdout.buffer.write(first)
                    sys.stdout.buffer.flush()
                    break

            status = child.wait()
            reader.join()
            reason = bytes(pending)
            if command in (b"list\n", b"stateless-connect git-upload-pack\n"):
                try:
                    settings = json.loads(config.with_suffix(".json").read_bytes())
                except FileNotFoundError:
                    settings = {}
                denied = re.search(rb"could not read (?:Username|Password)|unable to get password from user|Authentication failed"
                                   rb"|credential helper .* told us to quit|returned error: 40[134]|[Rr]epository .*not found", reason)
                offline = re.search(rb"Could not resolve (?:host|proxy)|Failed to connect|Connection reset by peer|Empty reply from server|(?:Connection|Operation) timed out|Timeout was reached", reason)
                if settings and (denied or (settings.get("managed") and offline)):
                    # The second transport connects only to the authenticated loopback endpoint.
                    loopback = f"http://127.0.0.1:{settings['port']}/{repository}.git"
                    retry = ["git", "--exec-path=" + str(Path(native).parent), "-c", "include.path=" + str(config),
                             "-c", "credential.helper=", "-c", "credential.interactive=false", "remote-https", name, loopback]
                    status = resume_transport(retry, setup, command,
                                              env={**os.environ, "GIT_ALLOW_PROTOCOL": "http", "GIT_TERMINAL_PROMPT": "0"})
                    if status:
                        sys.stderr.buffer.write(reason)
                        sys.stderr.buffer.flush()
                    if status and denied:
                        print(f"For private access to {repository}, check GitHub sign-in on the coordinator "
                              "and the GitHub App installation and Contents: read permission on the repository.", file=sys.stderr)
                    return status
            sys.stderr.buffer.write(reason)
            return status
        with lock:
            sys.stderr.buffer.write(pending)
            sys.stderr.buffer.flush()
            pending = None
        status = finish_transport(child)
        reader.join()
        return status


def main(config, coordinator=None, app=None):
    os.umask(0o077)
    with http.server.ThreadingHTTPServer(("127.0.0.1", 0), Packages) as server:
        server.authorization = "Bearer " + secrets.token_hex(32)
        server.coordinator = coordinator
        server.app = app
        server.host_root = config.parent
        server.credential_lock = threading.Lock()
        server.credentials = queue.Queue()
        threading.Thread(target=server.serve_forever, daemon=True).start()
        native_dir = Path(subprocess.check_output(["/usr/bin/git", "--exec-path"], text=True).strip())
        install_transport(config, native_dir)
        publish(config, server.server_port, server.authorization, coordinator is not None)
        print("ready", flush=True)
        for line in sys.stdin:
            server.credentials.put(json.loads(line)["credential"])


if __name__ == "__main__":
    if sys.argv[1] == "--remote":
        sys.exit(remote(Path(sys.argv[2]), *sys.argv[3:]))
    else:
        main(Path(sys.argv[1]), *sys.argv[2:])
