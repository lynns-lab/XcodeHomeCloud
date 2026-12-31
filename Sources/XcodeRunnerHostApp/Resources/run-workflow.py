"""Execute one Actions workflow using a reserved slot on a runner."""
from collections import deque
import json
import os
import re
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import uuid


# act checks Docker before selecting native jobs. Only the socket warning uses its JSON logger.
DOCKER_SOCKET_WARNING = ("Couldn't get a valid docker connection: DOCKER_HOST was not set, couldn't be found "
                         "in the usual locations, and the container daemon socket ('-') is invalid")
DOCKER_ARCH_WARNING = ('level=warning msg= ⚠ You are using Apple M-series chip and you have not specified '
                       'container architecture,')


def run(engine, checkout, output, file, event, repository, sha, ref, base, presentation, runner,
        slot_name, *custom_labels, plan=False, planning_variables=None, repository_context=None):
    checkout = Path(checkout).resolve()
    workflow = (checkout / file).resolve()
    if not workflow.is_relative_to(checkout) or not workflow.is_file():
        raise ValueError('Workflow file must exist inside the transferred checkout.')
    job = Path(output) / (str(uuid.uuid4()).upper() + ".noindex")
    job.mkdir(parents=True)
    with tempfile.TemporaryDirectory(prefix='workflow-', dir=checkout.parent) as temporary, (job / 'workflow.log').open('w') as log:
        scratch = Path(temporary)
        home = scratch / 'home'
        home.mkdir()
        env = {'PATH': str(Path(engine).parent) + ':/usr/bin:/bin:/usr/sbin:/sbin',
               'HOME': str(home), 'LANG': 'en_US.UTF-8', 'TMPDIR': tempfile.gettempdir(),
               'ACT_DISABLE_VERSION_CHECK': '1'}
        if 'XCODE_RUNNER_SWIFT_BUILD' in os.environ:
            env['XCODE_RUNNER_SWIFT_BUILD'] = os.environ['XCODE_RUNNER_SWIFT_BUILD']
            env['SWBBUILDSERVICE_PATH'] = os.environ['SWBBUILDSERVICE_PATH']
        for key in ('DEVELOPER_DIR', 'XCODE_RUNNER_HOST_ROOT', 'XCODE_RUNNER_HOST_STORAGE_DIRECTORY',
                    'XCODE_RUNNER_HOST_CACHE_STORAGE_DIRECTORY', 'XCODE_RUNNER_HOST_CACHE_STORAGE_UUID',
                    'XCODE_RUNNER_HOST_STORAGE_UUID', 'XCODE_RUNNER_HOST_EXECUTABLE', 'XCODE_RUNNER_CACHE_SOCKET'):
            if key in os.environ:
                env[key] = os.environ[key]
        if 'XCODE_RUNNER_HOST_ROOT' in env:
            helpers = str(Path(env['XCODE_RUNNER_HOST_ROOT']) / 'package-git-core')
            git_path = str(Path(helpers).with_name('package-git-bin')) + ':' + env['PATH']
            for key in ('GIT_EXEC_PATH', 'TEST_RUNNER_GIT_EXEC_PATH'):
                if os.environ.get(key) == helpers:
                    env[key] = helpers
                    path_key = key.removesuffix("GIT_EXEC_PATH") + "PATH"
                    env[path_key] = git_path
        if plan:
            env['XCODE_RUNNER_PLAN'] = '1'
        else:
            env['XCODE_RUNNER_WORKFLOW_RUNNER_NAME'] = slot_name
            if 'XCODE_RUNNER_WORKFLOW_SLOT_FD' in os.environ:
                env['XCODE_RUNNER_WORKFLOW_SLOT_FD'] = os.environ['XCODE_RUNNER_WORKFLOW_SLOT_FD']
        if 'XCODE_RUNNER_HOST_ROOT' in env:
            env['XCODE_RUNNER_WORKFLOW_DIRECTORY'] = str(scratch)
        head = ref.removeprefix('refs/heads/')
        owner, name = repository.split('/', 1)
        repo = {'full_name': repository, 'name': name, 'owner': {'login': owner}}
        if repository_context:
            repo['id'] = repository_context['id']
            if 'ownerID' in repository_context:
                repo['owner']['id'] = repository_context['ownerID']
            if 'isPrivate' in repository_context:
                repo['private'] = repository_context['isPrivate']
        payload = {'repository': dict(repo, default_branch=base), 'ref': ref, 'after': sha}
        if event.startswith('pull_request'):
            payload['pull_request'] = {'head': {'ref': head, 'sha': sha}, 'base': {'ref': base}}
        if event == 'pull_request':
            pull_request = payload['pull_request']
            pull_request['head']['repo'] = repo
            pull_request['base']['repo'] = repo
            pull_request['base']['label'] = owner + ':' + base
            if ref.startswith('refs/heads/'):
                pull_request['head']['label'] = owner + ':' + head
        event_file = scratch / 'event.json'
        event_file.write_text(json.dumps(payload))
        args = [engine, event, '--json', '--directory', str(checkout), '--workflows', str(workflow),
                '--eventpath', str(event_file), '--concurrent-jobs', '1', '--no-cache-server',
                '--container-daemon-socket', '-', '--use-gitignore=false', '--action-cache-path', str(scratch/'actions'),
                '--env-file', '/dev/null', '--var-file', '/dev/null',
                '--secret-file', '/dev/null', '--input-file', '/dev/null']
        if not plan:
            args.extend(['--artifact-server-path', str(job / 'artifacts'), '--artifact-server-addr', '127.0.0.1',
                         '--artifact-server-port', '0'])
        for key, value in {'GITHUB_REPOSITORY': repository, 'SHA_REF': sha, 'GITHUB_REF': ref,
                           'GITHUB_REPOSITORY_ID': str(repo.get('id', '')),
                           'GITHUB_REPOSITORY_OWNER_ID': str(repo['owner'].get('id', '')),
                           'GITHUB_BASE_REF': base if event.startswith('pull_request') else '',
                           'GITHUB_HEAD_REF': head if event.startswith('pull_request') else ''}.items():
            args.extend(['--env', key + '=' + value])
        for label in dict.fromkeys(custom_labels):
            args.extend(['--platform', label + '=-self-hosted'])
        if not plan and 'XCODE_RUNNER_REMOTE_OPERATION_LEASE' in os.environ:
            # Workflow steps reopen the lease because the engine only passes standard I/O descriptors to them.
            args.extend(['--env', 'XCODE_RUNNER_REMOTE_OPERATION_LEASE=' + os.environ['XCODE_RUNNER_REMOTE_OPERATION_LEASE']])
        if not plan and 'XCODE_RUNNER_SWIFT_BATCH_CONFIG' in os.environ:
            # act inherits host variables only when the workflow or job has not supplied its own value.
            env['XCODE_XCCONFIG_FILE'] = os.environ['XCODE_RUNNER_SWIFT_BATCH_CONFIG']
        for key in ('XCODE_RUNNER_CLIENT_CACHE_NAMESPACE', 'XCODE_RUNNER_CACHE_SOCKET', 'XCODE_RUNNER_DEVELOPMENT_SIGNING_SOCKET'):
            if not plan and key in os.environ:
                args.extend(['--env', key + '=' + os.environ[key]])
        # act searches for its user settings in HOME and its project settings in its launch directory.
        # Keep the slot reserved until the engine finishes, even if the service stops first.
        descriptors = (tuple(int(os.environ[key]) for key in
                             ('XCODE_RUNNER_REMOTE_OPERATION_FD', 'XCODE_RUNNER_WORKFLOW_SLOT_FD') if key in os.environ)
                       if not plan else ())
        values = {'variables': planning_variables or {}, 'secrets': {}}
        if not plan and os.environ.pop('XCODE_RUNNER_REPOSITORY_INPUT', None) == '1':
            values = json.load(sys.stdin)
        if values['variables']:
            variables = scratch / 'variables.yml'
            variables.write_text(json.dumps(values['variables'], ensure_ascii=False))
            args[args.index('--var-file') + 1] = str(variables)
        masks = {line for value in values['secrets'].values() for line in value.splitlines() if line}

        def masked(text):
            ranges = []
            for value in masks:
                start = text.find(value)
                while start != -1:
                    ranges.append((start, start + len(value)))
                    start = text.find(value, start + 1)
            if not ranges:
                return text
            parts, cursor = [], 0
            for start, end in sorted(ranges):
                if start >= cursor:
                    parts.extend((text[cursor:start], '***'))
                cursor = max(cursor, end)
            return ''.join(parts) + text[cursor:]

        # act chooses its YAML parser by extension. Point the secret file at an anonymous
        # descriptor so native steps inherit neither values nor a named file on disk.
        with tempfile.TemporaryFile() as source:
            if values['secrets']:
                # Nested builds must share this run's cleanup lifetime, not the persistent build directory.
                args.extend(['--env', 'XCODE_RUNNER_PRIVATE_WORKFLOW=1'])
                secrets = scratch / 'secrets.yml'
                secrets.symlink_to('/dev/stdin')
                source.write(json.dumps(values['secrets'], ensure_ascii=False).encode())
                source.seek(0)
                args[args.index('--secret-file') + 1] = str(secrets)
            child = subprocess.Popen(args, cwd=scratch, env=env, stdin=source, stdout=subprocess.PIPE,
                                     stderr=subprocess.STDOUT, text=True, errors='replace', start_new_session=True,
                                     pass_fds=descriptors)
        try:
            jobs = {}
            recent = {}
            failure = None
            teardown_failed = False
            log_line = 1
            arch_warning = False
            for line in child.stdout:
                try:
                    record = json.loads(line)
                except ValueError:
                    record = None
                socket_warning = (record is not None and record.get('level') == 'warning'
                                  and 'job' not in record and not record.get('raw_output')
                                  and record.get('msg') == DOCKER_SOCKET_WARNING)
                trailing_blank = arch_warning and line == '\n'
                arch_warning = line.startswith(DOCKER_ARCH_WARNING)
                if socket_warning or arch_warning or trailing_blank:
                    continue
                message = line
                if record is not None:
                    raw_name = record.get('job', '')
                    name = raw_name.strip()
                    body = str(record.get('msg', ''))
                    if not record.get('raw_output') and body.startswith('Error while stop job container:'):
                        teardown_failed = True
                    message = ('[' + raw_name + '] ' if name else '') + body
                    if name:
                        job_id = record.get('jobID') or raw_name
                        identity = (job_id, raw_name, json.dumps(record.get('matrix', {}), sort_keys=True))
                        job_result = jobs.setdefault(identity, {'id': masked(job_id), 'name': masked(raw_name).strip(), 'status': 'incomplete'})
                        if record.get('raw_output') and body:
                            # Only raw step output contains Xcode's per-build cache summary.
                            for note in re.finditer(r'^note: ([0-9]{1,18}) hits? / ([0-9]{1,18}) cacheable tasks? \([0-9]+%\)\r?$', body, re.MULTILINE):
                                hits, tasks = map(int, note.groups())
                                if 0 <= hits <= tasks and tasks > 0:
                                    cache = job_result.setdefault('compilationCache', {'hits': 0, 'cacheableTasks': 0})
                                    if cache['cacheableTasks'] + tasks <= sys.maxsize:
                                        cache['hits'] += hits
                                        cache['cacheableTasks'] += tasks
                            step = record.get('step')
                            previous, lines = recent.setdefault(identity, (step, deque(maxlen=3)))
                            if previous != step:
                                lines = deque(maxlen=3)
                                recent[identity] = (step, lines)
                            lines.append(masked(body).rstrip()[:240])
                        if record.get('stepConclusion', record.get('stepResult')) == 'failure' and 'step' not in job_result:
                            job_result['logLine'] = log_line
                            job_result['step'] = masked(str(record.get('step') or body))[:240]
                            if identity in recent and recent[identity][0] == record.get('step'):
                                job_result['message'] = '\n'.join(recent[identity][1])
                        if 'jobResult' in record:
                            job_result['status'] = record['jobResult']
                            if record.get('allowedFailure'):
                                job_result['allowedFailure'] = True
                            if job_result['status'] == 'success':
                                job_result.pop('step', None)
                                job_result.pop('message', None)
                                job_result.pop('logLine', None)
                is_error = message.startswith(('Error:', 'panic:'))
                message = masked(message).rstrip()
                if is_error:
                    failure = message[:480]
                if presentation == 'verbose' or (plan and is_error):
                    print(message, flush=True)
                print(message, file=log, flush=True)
                log_line += message.count("\n") + 1
            status = child.wait()
            # act reports jobResult after its complete-job teardown, even for unsuccessful jobs.
            workflow_finished = (status >= 0 and not teardown_failed
                                 and (status == 0 or jobs)
                                 and all(j['status'] in ('success', 'failure', 'skipped') for j in jobs.values()))
            if not plan and workflow_finished and (lease_path := os.environ.get('XCODE_RUNNER_REMOTE_OPERATION_LEASE')):
                try:
                    Path(lease_path).with_name('workflow-complete').touch()
                except OSError as error:
                    print(f'Could not record workflow teardown: {error}', file=sys.stderr)
            if plan and status and not failure:
                print(f'The workflow planner exited with status {status}.', file=sys.stderr)
            if not plan and not status and not jobs:
                failure = 'No jobs were selected for this event and ref.'
                status = 1
        finally:
            if child.poll() is None:
                os.killpg(child.pid, signal.SIGTERM)
                try:
                    child.wait(timeout=22)
                except subprocess.TimeoutExpired:
                    os.killpg(child.pid, signal.SIGKILL)
                    child.wait()
            child.stdout.close()
    if not plan:
        outcome = 'failed' if status else 'passed'
        if not status and jobs and all(j['status'] == 'skipped' for j in jobs.values()):
            outcome = 'skipped'
        summary = {'status': outcome, 'runner': runner, 'jobs': list(jobs.values())}
        if outcome == 'skipped' and 'id' not in repo['owner']:
            missing = 'github.repository_owner_id' if 'id' in repo else 'github.repository_id and github.repository_owner_id'
            summary['message'] = (f'The coordinator could not determine {missing} for {repository}. '
                                  'Check job conditions and run `xcode-runner host github reload` to refresh the repository list.')
        if failure and not any(j['status'] == 'failure' for j in jobs.values()):
            summary['message'] = failure
        (job / 'summary.json').write_text(json.dumps(summary, ensure_ascii=False) + '\n')
    return status


def check_plan(engine, *labels):
    spec = json.load(sys.stdin)
    with tempfile.TemporaryDirectory(prefix='xrkw-plan-') as temp:
        checkout = Path(temp) / 'checkout'
        checkout.mkdir()
        directory = checkout / '.github/workflows'
        directory.mkdir(parents=True)
        for name, definition in spec.get('localWorkflows', {}).items():
            if Path(name).name != name:
                raise ValueError('Invalid local workflow filename.')
            (directory / name).write_text(definition)
        file = checkout / 'workflow.yml'
        file.write_text(spec['definition'])
        return run(engine, checkout, Path(temp) / 'output', file.name, spec['event'], spec['repository'],
                   spec['sha'], spec['ref'], spec['base'], 'concise', '', '', *labels, plan=True,
                   planning_variables=spec.get('planningVariables'), repository_context=spec.get('repositoryContext'))


def snapshot_git(source, destination, sha, ref, repository):
    """A shallow HEAD and the index for local checkout, without the developer's config, hooks or other refs."""
    env = {'PATH': '/usr/bin:/bin', 'HOME': destination, 'GIT_CONFIG_NOSYSTEM': '1',
           'GIT_CONFIG_GLOBAL': '/dev/null', 'GIT_TERMINAL_PROMPT': '0'}
    def git(directory, *args, **options):
        return subprocess.run(['git', '-C', directory, *args], env=env, check=True, **options)
    fmt = git(source, 'rev-parse', '--show-object-format', stdout=subprocess.PIPE).stdout.decode().strip()
    git(destination, 'init', '-q', '--template=', '--object-format=' + fmt)
    git(destination, 'fetch', '--quiet', '--depth=1', '--no-tags', '--no-recurse-submodules',
        '--no-write-fetch-head', source, sha)
    if ref.startswith(('refs/heads/', 'refs/tags/')):
        git(destination, 'update-ref', ref, sha)
    if ref.startswith('refs/heads/'):
        git(destination, 'symbolic-ref', 'HEAD', ref)
    else:
        git(destination, 'update-ref', '--no-deref', 'HEAD', sha)
    # The runner copies files into each job, so keep a ref even for a detached HEAD with no branches.
    git(destination, 'update-ref', 'refs/xcode-runner/snapshot', sha)
    git(destination, 'remote', 'add', 'origin', 'https://github.com/' + repository + '.git')
    # Preserve intent-to-add and sparse/assume-unchanged bits. Expand a split index into a standalone file
    # and remove machine-local filesystem monitor and untracked-cache extensions from this private copy.
    index_file = git(source, 'rev-parse', '--path-format=absolute', '--git-path', 'index',
                     stdout=subprocess.PIPE, text=True).stdout.strip()
    standalone = Path(destination) / '.git/index'
    if Path(index_file).is_file():
        shutil.copyfile(index_file, standalone)
        shared = subprocess.run(['git', '-C', source, 'rev-parse', '--shared-index-path'], check=True,
                                env={**env, 'GIT_INDEX_FILE': str(standalone)}, stdout=subprocess.PIPE, text=True).stdout.strip()
        if shared:
            shared = Path(index_file).parent / Path(shared).name
            shutil.copyfile(shared, standalone.parent / shared.name)
        subprocess.run(['git', '-C', source, 'update-index', '--no-split-index', '--no-fsmonitor',
                        '--no-untracked-cache', '--force-write-index'],
                       env={**env, 'GIT_INDEX_FILE': str(standalone)}, check=True)
        if shared:
            (standalone.parent / shared.name).unlink(missing_ok=True)
    index = subprocess.run(['git', '-C', source, 'ls-files', '--stage', '-z'], check=True,
                           env={**env, 'GIT_INDEX_FILE': str(standalone)}, stdout=subprocess.PIPE).stdout
    blobs = {entry.split(b' ', 2)[1] for entry in index.split(b'\x00') if entry and not entry.startswith(b'160000 ')}
    checked = git(destination, 'cat-file', '--batch-check', input=b'\n'.join(blobs), stdout=subprocess.PIPE).stdout
    missing = [line.split()[0] for line in checked.splitlines() if line.endswith(b' missing')]
    if missing:
        with tempfile.TemporaryFile() as pack:
            git(source, 'pack-objects', '--stdout', input=b'\n'.join(missing) + b'\n', stdout=pack)
            pack.seek(0)
            git(destination, 'index-pack', '--stdin', stdin=pack, stdout=subprocess.DEVNULL)
    subprocess.run(['/usr/bin/tar', '-cf', str(Path(destination) / 'metadata.tar'), '--no-mac-metadata',
                    '--no-xattrs', '-C', destination, '.git'], check=True)


def terminate(signum, frame):
    raise SystemExit(128 + signum)


if __name__ == '__main__':
    signal.signal(signal.SIGTERM, terminate)
    try:
        if sys.argv[1] == 'plan':
            sys.exit(check_plan(*sys.argv[2:]))
        if sys.argv[1] == 'snapshot-git':
            snapshot_git(*sys.argv[2:])
        else:
            context = os.environ.get('XCODE_RUNNER_WORKFLOW_REPOSITORY')
            sys.exit(run(*sys.argv[1:], repository_context=json.loads(context) if context else None))
    except (OSError, ValueError, RuntimeError, subprocess.CalledProcessError) as error:
        sys.exit(str(error))
