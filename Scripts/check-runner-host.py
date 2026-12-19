#!/usr/bin/env python3
"""Check the XcodeHomeRunner process against service fixtures and a launchd job."""
from datetime import datetime
import json
import fcntl
import os
from pathlib import Path
import plistlib
import pty
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import zlib

# Pass an ad-hoc signed app from build-runner-host.sh; the installer must reject it.
if len(sys.argv) != 3:
    sys.exit('Usage: check-runner-host.py XCODE_HOME_RUNNER_APP XCODE_RUNNER_CLI')
app = Path(sys.argv[1]).resolve()
executable = str(app/'Contents/MacOS/XcodeHomeRunner')
cli = Path(sys.argv[2]).resolve()
scripts = Path(__file__).resolve().parent
assert subprocess.check_output([cli, 'init', '--print']) == (scripts.parent / 'skills/xcode-runner/SKILL.md').read_bytes()

# Both executables carry the same build data, including when the CLI is run by itself.
def read_provenance(binary):
    return json.loads(subprocess.check_output(['xcrun', 'segedit', binary, '-extract', '__TEXT', '__xhr_build', '-']))


provenance = read_provenance(executable)
assert read_provenance(cli) == provenance
if (scripts.parent / '.git').exists():
    commit = subprocess.check_output(['git', '-C', scripts.parent, 'rev-parse', 'HEAD'], text=True).strip()
    assert provenance['sourceCommit'] == commit
datetime.strptime(provenance['builtAt'], '%Y-%m-%dT%H:%M:%SZ')
commit = provenance.get('sourceCommit', 'unknown')
dirty = ' (uncommitted changes)' if provenance.get('hasUncommittedChanges') else ''
assert subprocess.check_output([cli, '--version'], text=True).strip() == f"xcode-runner {commit}{dirty}, built {provenance['builtAt']}"


# Steps wait for the state they need. This limit only reports a process that hangs.
HANG_LIMIT = 120


def wait_for(predicate, description, seconds=HANG_LIMIT):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if predicate():
            return
        time.sleep(0.1)
    raise AssertionError(description)


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False


# Keep the input pipe open when Git exits before the first response, or when
# the build supervisor exits after requests start flowing through the relay.
relay = next((app/'Contents/Resources').glob('*/Contents/Resources/github-package-access.py'))
with tempfile.TemporaryDirectory(prefix='Package transport ') as temporary:
    root = Path(temporary)
    config = root/'github-packages.gitconfig'
    config.touch()
    git = root/'git'
    git.write_text("""#!/usr/bin/python3
import os, sys
from pathlib import Path
assert sys.stdin.buffer.readline() == b'stateless-connect git-upload-pack\\n'
if os.environ['SEND_RESPONSE'] == '1':
    print(flush=True)
    assert sys.stdin.buffer.readline() == b'next request\\n'
Path('transport-pid').write_text(str(os.getpid()))
sys.stdin.buffer.read()
""")
    git.chmod(0o700)
    for response, stop_supervisor in (('0', False), ('1', True)):
        native_pid = root/'transport-pid'
        environment = {**os.environ, 'PATH': f'{root}:/usr/bin:/bin', 'GIT_ASKPASS': '/usr/bin/false', 'SEND_RESPONSE': response}
        environment.pop('XCODE_RUNNER_BUILD_SUPERVISOR_PID', None)
        supervisor = None
        if stop_supervisor:
            supervisor = subprocess.Popen(['/bin/cat'], stdin=subprocess.PIPE, stdout=subprocess.DEVNULL)
            environment['XCODE_RUNNER_BUILD_SUPERVISOR_PID'] = str(supervisor.pid)
        parent = subprocess.Popen(
            ['/usr/bin/python3', '-c', '''
import subprocess, sys
from pathlib import Path
adapter = subprocess.Popen(sys.argv[1:], stdin=0)
Path('adapter-pid').write_text(str(adapter.pid))
sys.exit(adapter.wait())
''', '/usr/bin/python3', '-I', str(relay), '--remote', str(config), str(git),
             'origin', 'https://github.com/example/package.git'],
            cwd=root, stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, start_new_session=True,
            env=environment)
        adapter_pid = root/'adapter-pid'
        try:
            parent.stdin.write(b'stateless-connect git-upload-pack\n')
            if response == '1':
                parent.stdin.write(b'next request\n')
            parent.stdin.flush()
            wait_for(lambda: native_pid.exists() and native_pid.stat().st_size > 0
                     and adapter_pid.exists() and adapter_pid.stat().st_size > 0,
                     'The package transport did not start', seconds=10)
            adapter = int(adapter_pid.read_text())
            pids = [adapter, int(native_pid.read_text())]
            forwarder = subprocess.check_output(['/usr/bin/pgrep', '-P', str(adapter), '-x', 'cat'], text=True) if response == '1' else ''
            relay_pid = root/'forwarder-pid'
            relay_pid.write_text(forwarder.strip())
            if forwarder:
                pids.append(int(forwarder))
            owner = supervisor if supervisor is not None else parent
            owner.terminate()
            owner.wait(timeout=5)
            wait_for(lambda: not any(alive(pid) for pid in pids),
                     'The adapter retained its transport after its owner exited', seconds=5)
        finally:
            if supervisor is not None:
                supervisor.stdin.close()
                supervisor.wait(timeout=5)
            parent.stdin.close()
            if parent.poll() is None:
                parent.kill()
                parent.wait()
            for path in (adapter_pid, native_pid, root/'forwarder-pid'):
                if path.exists() and path.stat().st_size:
                    pid = int(path.read_text())
                    if alive(pid):
                        os.kill(pid, signal.SIGKILL)
                path.unlink(missing_ok=True)


class HostOutput:
    """Starts XcodeHomeRunner on a pseudo-terminal so its messages stay line-buffered and observable."""

    def __init__(self, arguments, log, **options):
        self.master, slave = pty.openpty()
        os.set_blocking(self.master, False)
        try:
            self.process = subprocess.Popen(arguments, stdout=slave, stderr=slave, **options)
        finally:
            os.close(slave)
        self.log = log
        self.output = bytearray()

    def contains(self, message):
        try:
            chunk = os.read(self.master, 65536)
        except (BlockingIOError, OSError):
            chunk = b''
        self.output.extend(chunk)
        self.log.write(chunk)
        self.log.flush()
        return message.encode() in self.output

    def close(self):
        os.close(self.master)


def stop_host(host, runners):
    if host.poll() is not None:
        return
    host.send_signal(signal.SIGTERM)
    try:
        host.wait(timeout=HANG_LIMIT)
    except subprocess.TimeoutExpired:
        host.kill()
        host.wait()
        for directory in runners.iterdir():
            if (directory/'pid.json').exists():
                pid = json.loads((directory/'pid.json').read_text())['pid']
                if alive(pid): os.kill(pid, signal.SIGTERM)


def fixture(root, name):
    directory = root / name
    directory.mkdir()
    home = root.parents[2]
    work = home/'Library/Application Support/XcodeRunnerKit/Storage/Work'/name
    work.mkdir(parents=True, exist_ok=True)
    (directory / '.runner').write_text(json.dumps({'agentId': zlib.crc32(name.encode()), 'agentName': name,
                                                        'gitHubUrl': 'https://github.com/fixture/Project', 'workFolder': str(work.resolve())}))
    (directory / '.xcode-home-runner-job.json').write_text(json.dumps({
        'name': name + '-ci-fixture', 'repositoryID': zlib.crc32(name.encode()), 'labels': ['fixture']}))
    (directory / '.xcode-runner-host').touch()
    (directory / 'worker.py').write_text('''import json, os, signal, time
from pathlib import Path
def stop(*args):
    Path('stopping').touch()
    delay = Path('stop-delay')
    if delay.exists(): time.sleep(float(delay.read_text()))
    Path('stopped').touch()
    raise SystemExit(0)
signal.signal(signal.SIGINT, stop)
signal.signal(signal.SIGTERM, stop)
pending = Path('pid.pending')
pending.write_text(json.dumps({'pid':os.getpid(), 'group':os.getpgrp(),
                              'developerDirectory':os.environ.get('DEVELOPER_DIR'),
                              'pinsXcode':os.environ.get('XCODE_RUNNER_GITHUB_XCODE_PINNED'),
                              'githubJob':os.environ.get('XCODE_RUNNER_GITHUB_JOB'),
                              'storage':os.environ.get('XCODE_RUNNER_HOST_STORAGE_DIRECTORY'),
                              'hostRoot':os.environ.get('XCODE_RUNNER_HOST_ROOT')}))
pending.replace('pid.json')
while True: time.sleep(1)
''')
    (directory / 'fixture-job.sh').write_text('''#!/bin/bash
trap 'kill -INT "$PID"' TERM INT
"${FIXTURE_PYTHON:-python3}" worker.py &
PID=$!
wait "$PID"
trap - TERM INT
wait "$PID"
''')
    (directory/'bin').mkdir()
    (directory/'externals').mkdir()
    # The credential from the local Actions service identifies the fixture assigned to this runner.
    service = '#!/bin/bash\nif [[ -n "${ACTIONS_RUNNER_INPUT_JITCONFIG:-}" ]]; then cd "$ACTIONS_RUNNER_INPUT_JITCONFIG" || exit 1; fi\nexec /bin/bash ./fixture-job.sh\n'
    for script in [directory/'bin/runsvc.sh', directory/'runsvc.sh']:
        script.write_text(service)
        script.chmod(0o755)
    return directory


# Without --host or an installed service, the app opens as a dashboard and creates no service files.
with tempfile.TemporaryDirectory(prefix='Dashboard test ') as temporary:
    home = Path(temporary)/'home'
    home.mkdir()
    with (Path(temporary)/'dashboard.log').open('wb') as log:
        # The smoke-test app must not become a login item in the CI account.
        watched = HostOutput([executable, '--home-directory', str(home), '-didSetUpDashboardLoginItem', 'YES'], log)
        try:
            wait_for(lambda: watched.contains('Dashboard started.'), 'The app did not open as a dashboard')
            assert not any(home.iterdir()), f'The dashboard created service files: {sorted(home.rglob("*"))}'
        finally:
            watched.process.kill()
            watched.process.wait()
            watched.close()
    # The bundled CLI passes the run to the app, which has no paired manager.
    dashboard_env = {key: value for key, value in os.environ.items()
                     if key not in ('GITHUB_ACTIONS', 'XCODE_RUNNER_HOST_ROOT', 'XCODE_RUNNER_HOST_STORAGE_DIRECTORY')}
    sent = subprocess.run(
        [str(app/'Contents/Helpers/xcode-runner'), 'build', '--package', '.', '--scheme', 'Probe'],
        env={**dashboard_env, 'HOME': str(home)}, cwd=temporary, capture_output=True, text=True)
    assert sent.returncode == 1 and sent.stderr.startswith('Error: '), f'The app did not take the operation: {sent}'
    assert not (Path(temporary)/'XcodeRunnerOutput').exists(), 'The CLI ran the build on the dashboard'
    assert not any(home.iterdir()), f'A remote submission created service files: {sorted(home.rglob("*"))}'


# The probe runs the same service with a local Actions message queue and a registration grant.
probe_build = ['xcrun', 'swift', 'build', '--package-path', str(scripts.parent), '--product', 'RunnerHostProbe']
subprocess.run(probe_build, check=True)
executable = str(Path(subprocess.check_output(probe_build + ['--show-bin-path'], text=True).strip()) / 'RunnerHostProbe')

with tempfile.TemporaryDirectory(prefix='RunnerHost test 日本語 ') as temporary:
    root = Path(temporary)
    home = root / 'home'
    host_root = home/'Library/Application Support/XcodeRunnerKit'
    installed_cli = host_root/'bin/xcode-runner'
    installed_cli.parent.mkdir(parents=True)
    shutil.copy2(cli, installed_cli)
    runners = home/'Library/XcodeRunnerKit/runners'
    runners.mkdir(parents=True)
    first = fixture(runners, '.hidden-first')
    excluded = fixture(runners, 'individual')
    (excluded / '.service').touch()
    arguments = [executable, '--host', '--home-directory', str(home)]
    environment = {**os.environ, 'HOME':str(home),
                   'PATH':str(Path(executable).parent)+os.pathsep+os.environ['PATH']}
    with (root/'host.log').open('w') as log:
        host = subprocess.Popen([Path(executable).name]+arguments[1:], cwd=root,
                                env=environment,
                                stdout=log, stderr=log)
        try:
            wait_for(lambda:(first/'pid.json').exists(), 'Hidden runner did not start')
            first_pid = json.loads((first/'pid.json').read_text())['pid']
            first_environment = json.loads((first/'pid.json').read_text())
            assert first_environment['storage'] == str((host_root/'Storage').resolve())
            assert Path(first_environment['hostRoot']).resolve() == host_root.resolve()
            assert not (excluded/'pid.json').exists()
            duplicate = subprocess.run(arguments, capture_output=True, timeout=HANG_LIMIT)
            assert duplicate.returncode != 0 and b'Another XcodeHomeRunner service' in duplicate.stderr
            second = fixture(runners, 'second')
            wait_for(lambda:(second/'pid.json').exists(), 'New runner was not discovered')
            second_pid = json.loads((second/'pid.json').read_text())['pid']
            first_group = json.loads((first/'pid.json').read_text())['group']
            second_group = json.loads((second/'pid.json').read_text())['group']
            assert first_group != second_group
            legacy = fixture(runners, 'legacy-migration')
            (legacy/'.xcode-runner-host').unlink()
            (legacy/'stop-delay').write_text('8')
            (legacy/'bin/runsvc.sh').write_text((legacy/'runsvc.sh').read_text())
            legacy_label = f'lynnpd.xcodehomerunner.legacy.{os.getpid()}'
            legacy_target = f'gui/{os.getuid()}/{legacy_label}'
            legacy_plist = root/'legacy.plist'
            legacy_plist.write_bytes(plistlib.dumps({
                'Label':legacy_label, 'ProgramArguments':['/bin/bash',str(legacy/'runsvc.sh')],
                'WorkingDirectory':str(legacy), 'RunAtLoad':True,
            }))
            (legacy/'.service').write_text(str(legacy_plist)+'\n')
            subprocess.run(['launchctl','bootstrap',f'gui/{os.getuid()}',str(legacy_plist)],check=True)
            try:
                wait_for(lambda:(legacy/'pid.json').exists(), 'Individual service did not start')
                legacy_pid = json.loads((legacy/'pid.json').read_text())['pid']
                migration = subprocess.Popen(['bash',str(scripts/'enable-hosted-runner.sh'),str(legacy)],
                                             env=environment, stdout=log,stderr=log)
                wait_for(lambda:(legacy/'stopping').exists(), 'Individual service did not start shutdown')
                assert alive(legacy_pid) and not (legacy/'.xcode-runner-host').exists()
                assert migration.wait(timeout=HANG_LIMIT) == 0
                assert not alive(legacy_pid)
                wait_for(lambda:json.loads((legacy/'pid.json').read_text())['pid']!=legacy_pid, 'Migrated service did not start')
            finally:
                subprocess.run(['launchctl','bootout',legacy_target],capture_output=True)
            crashed = fixture(runners, 'crashed-helper')
            wait_for(lambda:(crashed/'pid.json').exists(), 'Helper-crash fixture did not start')
            crash_process = json.loads((crashed/'pid.json').read_text())
            assert crash_process['group'] not in {first_group, second_group}
            os.kill(crash_process['group'], signal.SIGKILL)
            wait_for(lambda:not alive(crash_process['pid']), 'Runner survived its helper crash')
            assert alive(first_pid) and alive(second_pid)
            (crashed/'.xcode-runner-host').unlink()
            instant = fixture(runners, 'instant-exit')
            (instant/'fixture-job.sh').write_text('#!/bin/bash\nexit 0\n')
            instant_log = host_root/'logs/runners/instant-exit.log'
            wait_for(lambda:instant_log.exists() and 'Official runner service ended' in instant_log.read_text(), 'Immediate service exit was not observed')
            (first/'.xcode-runner-host').unlink()
            os.kill(first_pid, signal.SIGTERM)
            wait_for(lambda:(first/'stopped').exists() and not alive(first_pid), 'Removed runner did not stop')
            unregistered = fixture(runners, 'unregistered')
            wait_for(lambda:(unregistered/'pid.json').exists(), 'Runner to remove did not start')
            unregistered_pid = json.loads((unregistered/'pid.json').read_text())['pid']
            (unregistered/'.xcode-runner-removed').touch()
            os.kill(unregistered_pid, signal.SIGTERM)
            wait_for(lambda:not unregistered.exists(), 'Runner removed from GitHub kept its folder')
            assert not alive(unregistered_pid)
            host.send_signal(signal.SIGTERM)
            assert host.wait(timeout=HANG_LIMIT) == 0
            assert (second/'stopped').exists() and not alive(second_pid)
        finally:
            stop_host(host, runners)
        host_log = (root/'host.log').read_text()
        print(host_log)
        assert 'service ended: Error' not in host_log

    # Like the installed app, launchd's executable lives on the Mac even when the checkout is on a removable volume.
    launchd_executable = shutil.copy2(executable, root/'RunnerHostProbe')
    launched = fixture(runners, 'launchd')
    (launched/'stop-delay').write_text('8')
    label = f'lynnpd.xcodehomerunner.test.{os.getpid()}'
    target = f'gui/{os.getuid()}/{label}'
    plist = root/'service.plist'
    plist.write_bytes(plistlib.dumps({
        'Label':label, 'ProgramArguments':[str(launchd_executable), *arguments[1:]], 'RunAtLoad':True, 'ThrottleInterval':1,
        'KeepAlive':{'SuccessfulExit':False},
        'StandardOutPath':str(root/'launchd.stdout'),
        'StandardErrorPath':str(root/'launchd.stderr'),
    }))
    subprocess.run(['launchctl','bootstrap',f'gui/{os.getuid()}',str(plist)],check=True)
    try:
        try:
            wait_for(lambda:(launched/'pid.json').exists(), 'LaunchAgent runner did not start')
        except AssertionError:
            for output in [root/'launchd.stdout', root/'launchd.stderr', host_root/'logs/runners/launchd.log']:
                if output.exists(): print(output.name, output.read_text()[-2000:], file=sys.stderr)
            raise
        process = json.loads((launched/'pid.json').read_text())
        subprocess.run(['launchctl','kill','SIGKILL',target],check=True)
        wait_for(lambda:(launched/'stopping').exists(), 'Old service did not start shutdown')
        # The old helper still owns the lock during this delayed shutdown.
        assert alive(process['pid'])
        failed_start = subprocess.run(arguments, capture_output=True, timeout=HANG_LIMIT)
        assert failed_start.returncode != 0 and b'Another XcodeHomeRunner service' in failed_start.stderr
        assert json.loads((launched/'pid.json').read_text())['pid'] == process['pid']
        wait_for(lambda:not alive(process['pid']), 'Runner helper left a runner alive after the service crashed')
        # The installed LaunchAgent retries while any old helper holds the shared ownership lock.
        wait_for(lambda:json.loads((launched/'pid.json').read_text())['pid'] != process['pid'],
                 'LaunchAgent did not restart')
        restarted = json.loads((launched/'pid.json').read_text())
        assert restarted['pid'] != process['pid']
    finally:
        subprocess.run(['launchctl','bootout',target],check=True)
    wait_for(lambda:not alive(restarted['pid']), 'Runner survived service removal')
    pool_configuration = json.loads((host_root/'Pool/configuration.json').read_text())
    assert pool_configuration['maximumConcurrentJobs'] == 4, 'A new installation did not save the default execution limit'

    shutil.copytree(app, root/'packaging/XcodeHomeRunner.app', symlinks=True)
    setup = root/'packaging/XcodeHomeRunner.app/Contents/Resources/HostSetup'
    for name in ('install-runner-host.sh', 'install-github-runner.sh', 'enable-hosted-runner.sh', 'lock-host-storage.py',
                 'stop-runner-service.py', 'cleanup-runner-temp.sh', 'cleanup-runner-temp.py', 'authorize-first-launch.sh'):
        assert (setup/name).read_bytes() == (scripts/name).read_bytes(), f'Missing or outdated bundled setup script: {name}'
    bundled_cli = subprocess.run([str(app/'Contents/Helpers/xcode-runner'), '--help'], capture_output=True, text=True)
    assert bundled_cli.returncode == 0 and 'xcode-runner' in bundled_cli.stdout, 'The app has no working bundled CLI'
    tools = root/'tools'
    tools.mkdir()
    fake_launchctl = tools/'launchctl'
    fake_launchctl.write_text('#!/bin/bash\nexit 0\n')
    fake_launchctl.chmod(0o755)
    environment = {**os.environ, 'HOME':str(root/'home'), 'PATH':str(tools)+os.pathsep+os.environ['PATH']}
    rejected = subprocess.run(['bash',str(scripts/'install-runner-host.sh'),str(root/'packaging/XcodeHomeRunner.app')],env=environment,capture_output=True)
    assert rejected.returncode != 0 and b'certificate signing identity' in rejected.stderr
    assert not (root/'home/Applications').exists()

# A paused runner stops the services of idle runners, lets a runner finish its job, and starts them again when resumed.
with tempfile.TemporaryDirectory(prefix='RunnerHost pause ') as temporary:
    root = Path(temporary)
    home = root/'home'
    host_root = home/'Library/Application Support/XcodeRunnerKit'
    runners = home/'Library/XcodeRunnerKit/runners'
    runners.mkdir(parents=True)
    idle = fixture(runners, 'idle')
    busy = fixture(runners, 'busy')
    (idle/'no-work').touch()
    with (root/'host.log').open('wb') as log:
        watched = HostOutput([executable, '--host', '--home-directory', str(home)], log, env={**os.environ, 'HOME':str(home)})
        try:
            wait_for(lambda:(idle/'subscribed').exists() and (busy/'pid.json').exists(), 'Runner did not accept its job')
            busy_pid = json.loads((busy/'pid.json').read_text())['pid']
            (host_root/'paused').touch()
            (idle/'no-work').unlink()
            time.sleep(3)
            assert not (idle/'acquired').exists() and alive(busy_pid)
            os.kill(busy_pid, signal.SIGTERM)
            wait_for(lambda:not alive(busy_pid), 'The completed job did not exit')
            (host_root/'paused').unlink()
            wait_for(lambda:(idle/'pid.json').exists(), 'The resumed runner did not take its queued job')
        finally:
            stop_host(watched.process, runners)
            watched.close()

# GitHub jobs use the Xcode recorded with their labels even when discovery would now select another toolchain.
for remove_xcode, wide_environment in ((None, False), (None, True), ('before-acquire', False), ('during-jit', False)):
    with tempfile.TemporaryDirectory(prefix='RunnerHost Xcode ') as temporary:
        root = Path(temporary)
        home = root/'home'
        host_root = home/'Library/Application Support/XcodeRunnerKit'
        runners = home/'Library/XcodeRunnerKit/runners'
        runners.mkdir(parents=True)
        tools = root/'Fixture Xcode.app/Contents/Developer/usr/bin'
        tools.mkdir(parents=True)
        developer = tools.parents[1].resolve()
        (developer.parent/'version.plist').write_bytes(plistlib.dumps({'CFBundleShortVersionString': '27.2'}))
        for name, script in {
            'xcrun': 'tool="$1"; shift; exec "$(dirname "$0")/$tool" "$@"',
            'xcodebuild': '''if [ "$1" = -version ]; then
    touch "$DEVELOPER_DIR/unexpected-version-probe"
    exit 1
fi
printf 'Fixture build selected %s\\n' "$DEVELOPER_DIR"''',
        }.items():
            (tools/name).write_text('#!/bin/sh\n' + script + '\n')
            (tools/name).chmod(0o755)

        runner = fixture(runners, 'xcode')
        registration_path = runner/'.xcode-home-runner-job.json'
        registration = json.loads(registration_path.read_text())
        registration.update(labels=['fixture', 'xcode-27.2'], developerDirectory=str(developer))
        registration_path.write_text(json.dumps(registration))
        (runner/'no-work').touch()
        (runner/'required-label').write_text('xcode-27.2')
        if wide_environment:
            environment_bytes = 'DEVELOPER_DIR=/different-xcode\r\nOTHER=kept\r\n'.encode('utf-16')
            expected_environment = '\r\nOTHER=kept\r\n'.encode('utf-16')
        else:
            expected_environment = b'\r\n\xef\xbb\xbfDEVELOPER_DIR=/copied-snippet\r\nOTHER=kept\xff\r\n'
            environment_bytes = b'DEVELOPER_DIR=/different-xcode' + expected_environment
        (runner/'.env').write_bytes(environment_bytes)
        env = {**os.environ, 'HOME': str(home), 'DEVELOPER_DIR': str(root/'Unavailable selection'),
               'FIXTURE_PYTHON': str(Path(sys.executable).resolve())}
        with (root/'host.log').open('wb') as log:
            watched = HostOutput([executable, '--host', '--home-directory', str(home)], log, env=env)
            try:
                wait_for(lambda:(runner/'subscribed').exists(), 'Xcode runner did not connect')
                routing = runner/'routing-labels'
                assert not (developer/'unexpected-version-probe').exists()
                assert json.loads(routing.read_text()) == registration['labels']
                if remove_xcode == 'before-acquire':
                    (tools/'xcodebuild').unlink()
                    # Polling must keep the current labels until inventory sync or admission.
                    timeline = host_root/'logs/github-job-timeline.jsonl'

                    def empty_polls():
                        if not timeline.exists():
                            return 0
                        return sum(json.loads(line).get('httpStatus') == 202 for line in timeline.read_bytes().split(b'\n')[:-1])

                    before = empty_polls()
                    wait_for(lambda: empty_polls() >= before + 2, 'The idle runner stopped polling')
                    assert json.loads(routing.read_text()) == registration['labels']
                elif remove_xcode == 'during-jit':
                    (runner/'remove-xcode-at-jit').write_text(str(tools/'xcodebuild'))
                (runner/'no-work').unlink()
                if remove_xcode:
                    wait_for(lambda:json.loads(routing.read_text()) == ['fixture'], 'Unavailable Xcode labels were retained')
                    if remove_xcode == 'before-acquire':
                        assert not (runner/'acquired').exists(), 'An offer for the unavailable Xcode was acquired'
                    else:
                        assert (runner/'removed-jit-runner').exists(), 'The unused JIT runner was retained'
                        assert not (runner/'pid.json').exists(), 'A worker started after Xcode disappeared during JIT setup'
                    (runner/'required-label').write_text('fixture')
                wait_for(lambda:(runner/'pid.json').exists(), 'The eligible job did not start')
                if not remove_xcode:
                    worker = json.loads((runner/'pid.json').read_text())
                    assert worker['developerDirectory'] == str(developer)
                    assert (runner/'.xcode-home-runner-job/.env').read_bytes() == expected_environment
                if not remove_xcode and not wide_environment:
                    # An xcode-runner command in a job ignores changes to the runner default and honors workflow env.
                    defaults = host_root/'JobDefaults'
                    defaults.mkdir()
                    (defaults/'options.json').write_text(json.dumps({
                        'local': {'buildSettings': [], 'environment': [{
                            'id': '00000000-0000-0000-0000-000000000001', 'isEnabled': True,
                            'name': 'DEVELOPER_DIR', 'value': env['DEVELOPER_DIR'],
                        }]},
                        'inherited': {'buildSettings': [], 'environment': []},
                    }))
                    explicit = root/'Workflow Xcode.app/Contents/Developer'
                    shutil.copytree(developer, explicit)
                    command = [cli, 'build', '--package', scripts.parent/'Tests/Fixtures/BuildProbe',
                               '--scheme', 'BuildProbe', '--output-directory', root/'Build logs']
                    job_env = {**env, 'GITHUB_ACTIONS': 'true', 'GITHUB_REPOSITORY_ID': '1',
                               'XCODE_RUNNER_GITHUB_JOB': worker['githubJob'],
                               'XCODE_RUNNER_GITHUB_XCODE_PINNED': worker['pinsXcode'],
                               'XCODE_RUNNER_HOST_ROOT': worker['hostRoot'],
                               'XCODE_RUNNER_HOST_STORAGE_DIRECTORY': worker['storage'],
                               'XCODE_RUNNER_HOST_EXECUTABLE': executable}
                    for selection in (developer, explicit):
                        build = subprocess.run(command, env={**job_env, 'DEVELOPER_DIR': str(selection)},
                                               capture_output=True, text=True, timeout=HANG_LIMIT)
                        assert build.returncode == 0, (build.stdout, build.stderr)
                        assert f'Fixture build selected {selection}' in build.stdout, build.stdout
            finally:
                stop_host(watched.process, runners)
                watched.close()

# With one direct build in the pool, a GitHub offer remains unacquired. Disconnecting drains an accepted job.
with tempfile.TemporaryDirectory(prefix='RunnerHost admission ') as temporary:
    root = Path(temporary)
    home = root/'home'
    runners = home/'Library/XcodeRunnerKit/runners'
    runners.mkdir(parents=True)
    job = fixture(runners, 'github')
    (job/'recover-offer').touch()
    malformed = fixture(runners, 'damaged')
    (malformed/'.xcode-home-runner-job.json').write_text('{')
    (job/'expire-credentials').touch()
    (job/'retry-poll').touch()
    (job/'stale-demand').touch()
    host_root = home/'Library/Application Support/XcodeRunnerKit'
    pool = host_root/'Pool'
    timeline = host_root/'logs/github-job-timeline.jsonl'
    request_id = json.loads((job/'.runner').read_text())['agentId']

    def timeline_records():
        if not timeline.exists():
            return []
        # The service appends complete lines. A concurrent read may end inside the latest line.
        complete_lines = timeline.read_bytes().split(b'\n')[:-1]
        return [json.loads(line) for line in complete_lines]

    pool.mkdir(parents=True)
    subprocess.run([cli, 'pool', 'configure', '--pool-directory', pool, '--maximum-concurrent-jobs', '1'], check=True, capture_output=True)
    with (pool/'slot-0.lock').open('wb') as slot, (root/'host.log').open('wb') as log:
        fcntl.flock(slot, fcntl.LOCK_EX)
        host = subprocess.Popen([executable, '--host', '--home-directory', str(home)], stdout=log, stderr=log)
        try:
            wait_for(lambda:list(pool.glob('waiter-*.lock')), 'The GitHub offer did not reach the occupied pool')
            wait_for(lambda:(job/'capacity-after-offer').exists(), 'The runner did not report capacity after the offer')
            assert (job/'capacity-after-offer').read_text() == '0'
            assert not (job/'provisioned').exists()
            assert (job/'acknowledged').exists()
            wait_for(lambda:any(record['event'] == 'poolSample' and record['workload'] == 'xcode-runnerkit-simulator'
                                and record['pool'].get('activeSlots') == 1 and record['pool'].get('freeSlots') == 0
                                for record in timeline_records()), 'The timeline did not sample the occupied slot')
            stop_host(host, runners)
            records = timeline_records()
            offer = next(record for record in records if record['event'] == 'offerReceived')
            assert offer['repositoryID'] == request_id and offer['runnerRequestID'] == request_id
            assert offer['listener']['labels'] == ['fixture'] and offer['requestedLabels'] == ['fixture']
            assert offer['workflowRunID'] == 47 and offer['queueTime'] == '2026-01-01T12:00:00.123Z'
            assert offer['scaleSetAssignTime'] == '2026-01-01T12:01:00.000Z'
            queued = next(record for record in records if record['event'] == 'admissionQueued')
            assert queued['jobID'] == offer['jobID'] and queued['pollID'] == offer['pollID']
            assert any(record['event'] == 'availableJobsLookupFailed' and record['httpStatus'] == 503
                       and record['pollID'] == offer['pollID'] for record in records)
            response = next(record for record in records if record['event'] == 'pollResponded' and record['pollID'] == offer['pollID'])
            poll = next(record for record in records if record['event'] == 'pollSent' and record['pollID'] == response['pollID'])
            assert poll['capacity'] == 0 and poll['capacityReason'] == 'notSelected'
            assert poll['timestamp'] <= response['timestamp'] <= offer['timestamp']
            assert offer['workload'] == 'xcode-runnerkit-simulator'
            assert not any(record['event'] == 'slotAcquired' for record in records)

            host = subprocess.Popen([executable, '--host', '--home-directory', str(home)], stdout=log, stderr=log)
            wait_for(lambda:(job/'recovered-offer').exists(), 'An acknowledged offer was lost when the service restarted')
            assert not (job/'provisioned').exists()
            fcntl.flock(slot, fcntl.LOCK_UN)
            wait_for(lambda:(job/'pid.json').exists(), 'No job started after the slot opened')
            wait_for(lambda:(job/'poll-recovered').exists(), 'The queue did not resume polling during worker startup')
            wait_for(lambda:(job/'acknowledged-stale-demand').exists() and (job/'verified-demand').exists(),
                     'The queue did not acknowledge the stale snapshot and recover current demand')
            wait_for(lambda:any(record['event'] == 'jobStarted' and record.get('runnerRequestID') == request_id
                                for record in timeline_records()), 'The timeline did not record the GitHub job start')
            wait_for(lambda:any(record['event'] == 'pollSent' and record.get('capacityReason') == 'workerRunning'
                                and record.get('capacity') == 0 for record in timeline_records()),
                     'A running worker kept advertising its slot for the next assignment')
            job_records = [record for record in timeline_records() if record.get('runnerRequestID') == request_id]
            recovered = next(record for record in job_records if record.get('source') == 'availableJobsLookup')
            assert recovered['listener']['sessionID'] != offer['listener']['sessionID']
            assert recovered['jobID'] == offer['jobID'] and recovered['workflowRunID'] == 47
            assert recovered['requestedLabels'] == ['fixture'] and recovered['queueTime'] == offer['queueTime']
            milestones = ['admissionQueued', 'slotAcquired', 'githubAcquireStarted', 'githubAcquireFinished', 'runnerLaunched', 'jobStarted']
            events = [record for record in job_records
                      if record['listener'] == recovered['listener'] and record['event'] in milestones]
            assert [record['event'] for record in events] == milestones, events
            assert [record['timestamp'] for record in events] == sorted(record['timestamp'] for record in events)
            assert events[3]['acquired'] is True and events[4]['runnerID'] == request_id
            assert events[5]['runnerAssignTime'] == '2026-01-01T12:02:00.000Z'
            recorded = timeline.read_text()
            assert not any(value in recorded for value in ('fixture job details', 'fixture/Project', str(job), 'renewed-queue'))
            pid = json.loads((job/'sent-stale-demand').read_text())['pid']
            assert json.loads((job/'pid.json').read_text())['pid'] == pid and alive(pid) and not (job/'stopping').exists()
            (job/'no-work').touch()
            (home/'disconnected').touch()
            second = fixture(runners, 'next')
            (second/'unused-worker').touch()
            (second/'assigned').touch()
            try:
                fcntl.flock(slot, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                pass
            else:
                raise AssertionError('The job released its slot while its runner was still executing')
            os.kill(pid, signal.SIGTERM)
            wait_for(lambda:not alive(pid), 'The accepted job did not finish')
            # A new session connects on the next retry. The completed job and an idle registration use no slot.
            def reclaim_slot():
                try:
                    fcntl.flock(slot, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    return True
                except BlockingIOError:
                    return False
            wait_for(reclaim_slot, 'The completed GitHub job kept the slot')
            second_id = json.loads((second/'.runner').read_text())['agentId']
            wait_for(lambda:(home/f'denied-{second_id}').exists(), 'The disconnected manager still authorized a new runner')
            assert not (second/'provisioned').exists()
            (home/'disconnected').unlink()
            fcntl.flock(slot, fcntl.LOCK_UN)
            wait_for(lambda:(second/'pid.json').exists(), 'GitHub intake did not resume after reconnecting')
            unused_pid = json.loads((second/'pid.json').read_text())['pid']
            (second/'no-work').touch()
            (second/'withdrawn').touch()
            wait_for(lambda:not alive(unused_pid), 'An unused worker kept its slot after GitHub withdrew the job')
            wait_for(reclaim_slot, 'The withdrawn job left its execution slot occupied')
            wait_for(lambda:any(record['event'] == 'admissionEnded' and record.get('repositoryID') == second_id
                                for record in timeline_records()), 'The timeline did not record the withdrawn assignment')
            second_records = [record for record in timeline_records() if record.get('repositoryID') == second_id]
            unavailable = next(record for record in second_records if record['event'] == 'listenerUnavailable')
            assigned = next(record for record in second_records if record['event'] == 'assignmentReceived')
            completed = next(record for record in second_records if record['event'] == 'jobCompleted')
            queued = next(record for record in second_records if record['event'] == 'admissionQueued')
            ended = next(record for record in second_records if record['event'] == 'admissionEnded')
            assert unavailable['listener']['name'] == assigned['listener']['name']
            assert assigned['runnerRequestID'] == completed['runnerRequestID'] == 0
            assert assigned['jobID'] != completed['jobID']
            assert completed['finishTime'] == '2026-01-01T12:03:00.000Z'
            assert queued['source'] == 'assignment' and queued['jobID'] == ended['jobID'] == assigned['jobID']
            assert queued['pollID'] == ended['pollID'] == assigned['pollID'] == completed['pollID']
        finally:
            stop_host(host, runners)

with tempfile.TemporaryDirectory(prefix='RunnerHost blocked storage ') as temporary:
    root = Path(temporary)
    home = root/'home'
    host_root = home/'Library/Application Support/XcodeRunnerKit'
    runners = home/'Library/XcodeRunnerKit/runners'
    runners.mkdir(parents=True)
    environment = {**os.environ, 'HOME':str(home)}
    subprocess.run([str(cli), 'host', 'storage', 'configure', '--json'],
                   env=environment, check=True, capture_output=True)
    first = fixture(runners, 'first')
    registration = (first/'.runner').read_bytes()
    active_record = (host_root/'storage-directory').read_bytes()
    source = Path(active_record.decode())
    retained = [source/name/'retained' for name in ('Work', 'CompilationCache', 'Build')]
    for file in retained: file.write_text('preserved job data')
    destination = root/'Next job data'
    destination.mkdir()
    requested = str(destination.resolve()).encode()
    (host_root/'requested-storage-directory').write_bytes(requested)
    ready = root/'storage-held'
    holder = subprocess.Popen([sys.executable, '-c', '''import fcntl, sys, time
from pathlib import Path
with open(sys.argv[1], 'a+b') as coordinator:
    fcntl.flock(coordinator, fcntl.LOCK_EX)
    Path(sys.argv[2]).touch()
    while True: time.sleep(1)
''', str(host_root/'storage.lock'), str(ready)])
    watched = None
    host = None
    try:
        wait_for(ready.exists, 'External process did not hold the storage coordinator')
        with (root/'host.log').open('wb') as log:
            watched = HostOutput([executable, '--host', '--home-directory', str(home)], log, env=environment)
            host = watched.process
            wait_for(lambda: watched.contains('XcodeHomeRunner started for '),
                     'XcodeHomeRunner did not announce startup while storage was locked')
            assert host.poll() is None and not (first/'pid.json').exists()
            host.send_signal(signal.SIGTERM)
            # A service that waited for the held storage lock would not exit before the holder is released below.
            assert host.wait(timeout=HANG_LIMIT) == 0, bytes(watched.output)
        assert holder.poll() is None, 'Stopping the waiting service stopped the lock holder'
        with (host_root/'storage.lock').open('r+') as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                pass
            else:
                raise AssertionError('The storage coordinator was released during service shutdown')
        assert (host_root/'storage-directory').read_bytes() == active_record
        assert (host_root/'requested-storage-directory').read_bytes() == requested
        assert (first/'.runner').read_bytes() == registration
        assert not (first/'pid.json').exists()
        assert not (host_root/'storage-migration.json').exists()
        assert not list(destination.iterdir())
        assert all(file.read_text() == 'preserved job data' for file in retained)
        assert not list(source.rglob('.xcode-runner-migration-*'))
    finally:
        if host is not None and host.poll() is None:
            host.kill()
            host.wait(timeout=HANG_LIMIT)
        if watched is not None:
            watched.close()
        holder.terminate()
        holder.wait(timeout=HANG_LIMIT)

with tempfile.TemporaryDirectory(prefix='RunnerHost stalled filesystem ') as temporary:
    root = Path(temporary)
    home = root/'home'
    host_root = home/'Library/Application Support/XcodeRunnerKit'
    runners = home/'Library/XcodeRunnerKit/runners'
    runners.mkdir(parents=True)
    environment = {**os.environ, 'HOME': str(home)}
    subprocess.run([str(cli), 'host', 'storage', 'configure', '--json'],
                   env=environment, check=True, capture_output=True)
    first = fixture(runners, 'first')
    storage = Path((host_root/'storage-directory').read_text())
    disconnected = root/'Disconnected storage'
    storage.rename(disconnected)
    gate = root/'blocked'
    entered = root/'entered'
    os.mkfifo(gate)
    # Replace just the filesystem boundary. A cancelled Swift task cannot unblock this open.
    library = root/'block-storage.dylib'
    subprocess.run(['xcrun', 'clang', '-x', 'c', '-dynamiclib', '-o', library, '-'], check=True, input=b'''
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
static int block_mkdir(const char *path, mode_t mode) {
    const char *blocked = getenv("XCRK_BLOCKED_STORAGE_PATH");
    if (blocked && strcmp(path, blocked) == 0) {
        int marker = open(getenv("XCRK_BLOCKED_STORAGE_ENTERED"), O_CREAT | O_WRONLY, 0600);
        if (marker >= 0) close(marker);
        int fd = open(getenv("XCRK_BLOCKED_STORAGE_GATE"), O_RDONLY);
        if (fd >= 0) close(fd);
    }
    return mkdir(path, mode);
}
__attribute__((used, section("__DATA,__interpose")))
static const struct { const void *replacement; const void *original; } entry = {block_mkdir, mkdir};
''')
    with (root/'host.log').open('wb') as log:
        watched = HostOutput([executable, '--host', '--home-directory', str(home)], log,
                             env={**environment, 'DYLD_INSERT_LIBRARIES': str(library),
                                  'XCRK_BLOCKED_STORAGE_PATH': str(storage/'Work'),
                                  'XCRK_BLOCKED_STORAGE_GATE': str(gate),
                                  'XCRK_BLOCKED_STORAGE_ENTERED': str(entered)})
        host = watched.process
        try:
            wait_for(lambda: watched.contains('Waiting for runner storage'),
                     'XcodeHomeRunner did not wait for the disconnected storage')
            disconnected.rename(storage)
            wait_for(entered.exists, 'XcodeHomeRunner did not enter the blocked storage syscall', seconds=15)
            timeline = host_root/'logs/github-job-timeline.jsonl'
            wait_for(lambda: timeline.exists() and '"storagePreparationDelayed"' in timeline.read_text(),
                     'XcodeHomeRunner did not record that storage I/O stalled', seconds=30)
            assert not (first/'pid.json').exists(), 'Runner started with storage I/O blocked'
            host.send_signal(signal.SIGTERM)
            assert host.wait(timeout=15) == 0, bytes(watched.output)
            with (host_root/'runner-host.lock').open('rb') as ownership:
                fcntl.flock(ownership, fcntl.LOCK_EX | fcntl.LOCK_NB)
        finally:
            if host.poll() is None:
                host.kill()
                host.wait(timeout=HANG_LIMIT)
            watched.close()

with tempfile.TemporaryDirectory(prefix='RunnerHost unavailable storage ') as temporary:
    root = Path(temporary)
    home = root/'home'
    host_root = home/'Library/Application Support/XcodeRunnerKit'
    runners = home/'Library/XcodeRunnerKit/runners'
    runners.mkdir(parents=True)
    environment = {**os.environ, 'HOME':str(home)}
    subprocess.run([str(cli), 'host', 'storage', 'configure', '--json'],
                   env=environment, check=True, capture_output=True)
    first = fixture(runners, 'first')
    registration = (first/'.runner').read_bytes()
    source = Path((host_root/'storage-directory').read_text())
    (source/'Build/retained').write_text('preserved job data')
    unavailable = root/'Disconnected storage'
    source.rename(unavailable)
    with (root/'host.log').open('wb') as log:
        watched = HostOutput([executable, '--host', '--home-directory', str(home)], log, env=environment)
        host = watched.process
        try:
            wait_for(lambda: watched.contains('Waiting for runner storage'),
                     'XcodeHomeRunner did not wait for unavailable storage')
            assert not (first/'pid.json').exists(), 'Runner started before its storage was available'
            assert not source.exists(), 'XcodeHomeRunner recreated the unavailable storage parent'
            unavailable.rename(source)
            wait_for(lambda:(first/'pid.json').exists(), 'Runner did not start when storage returned')
            assert host.poll() is None, 'Storage recovery replaced the service process'
            assert json.loads((first/'pid.json').read_text())['storage'] == str(source)
            assert (first/'.runner').read_bytes() == registration
            assert (source/'Build/retained').read_text() == 'preserved job data'
        finally:
            stop_host(host, runners)
            watched.close()

with tempfile.TemporaryDirectory(prefix='RunnerHost blocked pool ') as temporary:
    root = Path(temporary)
    home = root/'home'
    host_root = home/'Library/Application Support/XcodeRunnerKit'
    runners = home/'Library/XcodeRunnerKit/runners'
    runners.mkdir(parents=True)
    pool = host_root/'Pool'
    pool.mkdir(parents=True)
    ready = root/'pool-held'
    holder = subprocess.Popen([sys.executable, '-c', '''import fcntl, sys, time
from pathlib import Path
with open(sys.argv[1], 'a+b') as coordinator:
    fcntl.flock(coordinator, fcntl.LOCK_EX)
    ready = Path(sys.argv[2])
    pending = ready.with_suffix('.pending')
    pending.write_text('locked')
    pending.replace(ready)
    while True: time.sleep(1)
''', str(pool/'pool.lock'), str(ready)])
    try:
        wait_for(ready.exists, 'External process did not hold the pool coordinator')
        first = fixture(runners, 'first')
        arguments = [executable, '--host', '--home-directory', str(home)]
        with (root/'host.log').open('w') as log:
            host = subprocess.Popen(arguments, stdout=log, stderr=log)
            try:
                wait_for(lambda:(first/'subscribed').exists(), 'Pool status wait prevented initial runner discovery')
                second = fixture(runners, 'second')
                wait_for(lambda:(second/'subscribed').exists(), 'Pool status wait prevented new runner discovery')
                assert not (first/'acquired').exists() and not (second/'acquired').exists()
                (first/'.xcode-runner-host').unlink()
                host.send_signal(signal.SIGTERM)
                assert host.wait(timeout=HANG_LIMIT) == 0
                assert holder.poll() is None, 'The pool coordinator must remain held throughout service shutdown'
            finally:
                stop_host(host, runners)
    finally:
        holder.terminate()
        holder.wait(timeout=HANG_LIMIT)
    assert not (pool/'capacity').exists(), 'Reading service status configured an unused pool'

with tempfile.TemporaryDirectory(prefix='RunnerHost storage change ') as temporary:
    root = Path(temporary)
    home = root/'home'
    host_root = home/'Library/Application Support/XcodeRunnerKit'
    runners = home/'Library/XcodeRunnerKit/runners'
    runners.mkdir(parents=True)
    first = fixture(runners, 'first')
    credential = b'unchanged registration credentials'
    (first/'.credentials').write_bytes(credential)
    arguments = [executable, '--host', '--home-directory', str(home)]
    with (root/'host.log').open('w') as log:
        host = subprocess.Popen(arguments, stdout=log, stderr=log)
        try:
            wait_for(lambda:(first/'pid.json').exists(), 'Storage fixture runner did not start')
            original_process = json.loads((first/'pid.json').read_text())
            original_registration = (first/'.runner').read_bytes()
            source = Path((host_root/'storage-directory').read_text())
            for name in ['Work', 'CompilationCache', 'Build']:
                (source/name/'retained').write_text('preserved job data')
            destination = root/'New job data'
            destination.mkdir()
            (host_root/'requested-storage-directory').write_text(str(destination.resolve()))
            # Discovering a runner added after the save shows that the service scanned with the selection pending.
            discovered = fixture(runners, 'after-selection')
            wait_for(lambda:(discovered/'pid.json').exists(), 'XcodeHomeRunner did not discover a runner after the storage selection was saved')
            assert json.loads((discovered/'pid.json').read_text())['storage'] == str(source)
            assert alive(original_process['pid']), 'Saving a storage selection stopped an active runner'
            assert (first/'.runner').read_bytes() == original_registration
            assert (host_root/'storage-directory').read_text() == str(source)
            stop_host(host, runners)
            assert not alive(original_process['pid'])
            (first/'pid.json').unlink()
            host = subprocess.Popen(arguments, stdout=log, stderr=log)
            wait_for(lambda:(first/'pid.json').exists(), 'Runner did not start after storage migration')
            migrated_process = json.loads((first/'pid.json').read_text())
            assert migrated_process['storage'] == str(destination.resolve())
            registration = json.loads((first/'.runner').read_text(encoding='utf-8-sig'))
            assert registration['workFolder'] == str((destination/'Work/first').resolve())
            assert (first/'.credentials').read_bytes() == credential
            for name in ['Work', 'CompilationCache', 'Build']:
                assert (source/name/'retained').read_text() == 'preserved job data'
                assert (destination/name/'retained').read_text() == 'preserved job data'
            collision = root/'Occupied storage'
            (collision/'Work').mkdir(parents=True)
            (collision/'Work/foreign').write_text('keep existing data')
            (host_root/'requested-storage-directory').write_text(str(collision.resolve()))
            stop_host(host, runners)
            (first/'pid.json').unlink()
            with (root/'failed-host.log').open('wb') as failed_log:
                watched = HostOutput(arguments, failed_log)
                host = watched.process
                try:
                    # Runner services start only after storage preparation succeeds.
                    wait_for(lambda: watched.contains('Runner storage preparation failed'),
                             'XcodeHomeRunner did not report the failed storage migration')
                    assert host.poll() is None, 'Storage failure stopped the service instead of keeping settings available'
                    assert not (first/'pid.json').exists(), 'A listener started after storage migration failed'
                    stop_host(host, runners)
                finally:
                    watched.close()
            assert (host_root/'storage-directory').read_text() == str(destination.resolve())
            assert (collision/'Work/foreign').read_text() == 'keep existing data'
            replacement = root/'Replacement storage'
            replacement.mkdir()
            (host_root/'requested-storage-directory').write_text(str(replacement.resolve()))
            stop_host(host, runners)
            host = subprocess.Popen(arguments, stdout=log, stderr=log)
            wait_for(lambda:(first/'pid.json').exists(), 'Saving another folder did not recover the next service launch')
            assert json.loads((first/'pid.json').read_text())['storage'] == str(replacement.resolve())
            assert (replacement/'Work/retained').read_text() == 'preserved job data'
        finally:
            stop_host(host, runners)

print('PASS: dashboard launch without service files, a remote submission handed to the app, pausing and resuming runner services around a job, runner lifecycle, hidden runner discovery, removal of runners unregistered from GitHub, prompt shutdown while storage is locked, recovery when unavailable storage returns, pool-lock independence, storage snapshot, next-launch migration, retained source and credentials, visible failure without listeners, and recovery with another storage folder')
