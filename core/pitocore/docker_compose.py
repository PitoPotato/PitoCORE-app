"""Run Compose with the inputs recorded on its containers."""
import asyncio
import json
import os
import re
from contextlib import ExitStack
from pathlib import Path
from tempfile import TemporaryDirectory

from .docker import COMPOSE, confirmation, fields, validation
from .jobs import ESCAPE
from .errors import ApiError, bad, missing

PROJECT = re.compile(r'[a-z0-9][a-z0-9_-]{0,200}')
ACTIONS = ('start', 'stop', 'restart', 'down', 'pull', 'up')
UNSET = re.compile(r'The (?:\\?")?[A-Za-z_][A-Za-z0-9_]*(?:\\?")? variable is not set\. Defaulting to a blank string\.')


class Compose:
    def __init__(self, docker):
        self.docker = docker

    def projects(self, inventory):
        projects = {}
        for row, item in inventory:
            labels = self.docker.labels(item)
            if name := labels.get(COMPOSE + 'project'):
                projects.setdefault(name, []).append((row, item, labels))
        return projects

    def path(self, raw, folder=None, directory=False):
        if not isinstance(raw, str) or not raw or any(not char.isprintable() for char in raw):
            raise bad('Invalid Compose path')
        try:
            path = Path(raw).expanduser()
        except RuntimeError:
            raise bad('This Compose path cannot be used') from None
        if folder is not None and not path.is_absolute():
            path = folder / path
        resolved = self.docker.files.resolve(str(path), reveal=True)
        if not (resolved.is_dir() if directory else resolved.is_file()):
            raise bad('A Compose path has the wrong type')
        return path

    def inputs(self, members):
        keys = ('working_dir', 'config_files', 'environment_file')
        values = [tuple(labels.get(COMPOSE + 'project.' + key) or None for key in keys) for _, _, labels in members]
        folder, files, env = values[0]
        summary = {'folder': folder, 'files': files.split(',') if files else [], 'can_up': False, 'up_problem': None}
        if len(set(values)) != 1:
            return summary | {'up_problem': 'files_differ'}, None
        if not folder or not files:
            return summary | {'up_problem': 'files_missing'}, None
        try:
            inputs = self.paths(folder, summary['files'], env.split(',') if env else [])
        except ApiError as error:
            summary['up_problem'] = 'outside_roots' if error.code == 'outside' else 'files_missing'
            return summary, None
        return summary | {'can_up': True}, inputs

    def paths(self, folder, files, env_files):
        folder = self.path(str(folder), directory=True)
        files = [self.path(str(file), folder) for file in files]
        env_files = [self.path(str(file), folder) for file in env_files]
        if not env_files:
            default = folder / '.env'
            try:
                default.lstat()
            except FileNotFoundError:
                pass
            except OSError:
                raise bad('The default Compose environment file cannot be read') from None
            else:
                self.path(str(default))
        return folder, files, env_files

    def protected(self, members):
        return any(row['id'] in self.docker.services.config.protected for row, _, _ in members)

    async def overview(self):
        async def summary(source):
            inventory = await self.docker.inventory(source)
            version = (await self.docker.read(source, 'version', '--format', '{{.Server.Version}}')).strip()
            projects = []
            for name, members in sorted(self.projects(inventory).items()):
                paths, _ = self.inputs(members)
                paths['can_up'] &= bool(PROJECT.fullmatch(name))
                projects.append(dict(source=source.name, name=name, containers=len(members),
                                     running=sum(item['State']['Status'] == 'running' for _, item, _ in members),
                                     protected=self.protected(members), **paths))
            return dict(version=version, containers=len(inventory),
                        running=sum(item['State']['Status'] == 'running' for _, item in inventory)), projects

        sources = self.docker.services.sources
        found, errors = await self.docker.services.source_results([(s.name, summary(s)) for s in sources.values()])
        messages = {row['source']: row['message'] for row in errors}
        return dict(sources=[
            dict(name=name, ok=name in found, message=messages.get(name), manage=source.manage,
                 **(found[name][0] if name in found else dict(version=None, containers=0, running=0)))
            for name, source in sources.items()],
            projects=[project for _, projects in found.values() for project in projects])

    async def cli(self, source, name, inputs, *command, tail=False, timeout=1800):
        folder, files, env_files = inputs
        env = {key: value for key, value in os.environ.items() if not key.upper().startswith('COMPOSE_')}
        env.update(COMPOSE_REMOVE_ORPHANS='false', COMPOSE_PROGRESS='plain')
        args = ['compose']
        if name:
            args += ['--project-name', name]
        if files:
            args += ['--project-directory', str(folder)]
        for file in files:
            args += ['--file', str(file)]
        for file in env_files:
            args += ['--env-file', str(file)]
        if tail:
            return await self.docker.command(source, *args, *command, timeout=timeout, cwd=folder, env=env)
        return await self.docker.run(source, *args, *command, timeout=timeout, cwd=folder, env=env, group=True)

    async def checked(self, source, name, inputs):
        code, output = await self.cli(source, name, inputs, 'config', '--quiet')
        if warning := UNSET.search(ESCAPE.sub('', output)):
            raise ApiError(409, 'unset_variable', warning[0].replace('\\"', '"'))
        if code:
            raise ApiError(502, 'compose_config', 'Compose could not validate the project configuration')

    def submit(self, source, name, action, data, device):
        validation(name, PROJECT, 'project name')
        fields(data, 'confirm')
        if 'confirm' in data and not isinstance(data['confirm'], str):
            raise bad('Invalid project confirmation')
        if action not in ACTIONS:
            raise bad('Invalid Compose action')
        if action == 'down':
            confirmation(data.get('confirm'), name)

        async def work(job):
            members = self.projects(await self.docker.inventory(source)).get(name)
            if not members:
                raise missing('This Compose project does not exist')
            if action in ('stop', 'restart', 'up') and self.protected(members):
                confirmation(data.get('confirm'), name)
            with ExitStack() as locks:
                if action != 'pull':
                    for row, _, _ in members:
                        locks.enter_context(self.docker.services.changing(row['id']))
                if action in ('up', 'pull'):
                    _, inputs = self.inputs(members)
                    if inputs is None:
                        raise ApiError(409, 'compose_files', 'Compose files are missing, outside the roots or inconsistent')
                    await self.checked(source, name, inputs)
                    return await self.up_or_pull(source, name, inputs, action)
                with TemporaryDirectory(dir=self.docker.services.config.data_dir) as empty:
                    result = await self.cli(source, name, (Path(empty), [], []), action, tail=True, timeout=300)
                    if action == 'stop' and result[0] == 0 and self.docker.services.on_stop is not None:
                        await self.docker.services.on_stop(source.name, [row['instance'] for row, _, _ in members])
                    return result

        timeout = 1800 if action in ('up', 'pull') else 300
        return self.docker.submit(source, 'project.' + action, name, device, work, key=('project', name), timeout=timeout)

    async def up_or_pull(self, source, name, inputs, action):
        command = ('up', '--detach') if action == 'up' else ('pull', '--ignore-buildable')
        return await self.cli(source, name, self.paths(*inputs), *command, tail=True)

    def create(self, source, data, device, *, prepare=None, ready=None):
        fields(data, 'file name')
        name = validation(data['name'], PROJECT, 'project name') if 'name' in data else None
        file = None if prepare else self.path(data.get('file'))

        async def work(job):
            if prepare:
                if name in self.projects(await self.docker.inventory(source)):
                    raise ApiError(409, 'exists', 'A Compose project already has this name')
                self.docker.jobs.progress(job, 'Checking the port and folders')
                generated = await asyncio.to_thread(prepare)
                inputs = self.paths(generated.parent, [generated], [])
                await self.checked(source, name, inputs)
                self.docker.jobs.progress(job, 'Starting the app and waiting for health checks')
                # No Compose output, even on failure. It may contain interpolated secrets.
                try:
                    code, _ = await self.cli(source, name, inputs, 'up', '--detach', '--wait',
                                             '--wait-timeout', '300', tail=True)
                    if code:
                        raise ApiError(502, 'app_failed', 'Compose could not start the app or a health check failed')
                except BaseException:
                    code, _ = await self.cli(source, name, inputs, 'stop', tail=True, timeout=90)
                    if code:
                        raise ApiError(502, 'stop_failed', 'Installation failed and Compose could not stop the app')
                    raise
                self.docker.jobs.progress(job, 'Waiting for the web page')
                answered = await asyncio.to_thread(ready)
                return 0, 'App started' if answered else 'App started, but its web page does not answer yet'
            inputs = self.paths(file.parent, [file], [])
            await self.checked(source, name, inputs)
            project = name
            if project is None:
                code, output = await self.cli(source, None, inputs, 'config', '--format', 'json')
                if code:
                    raise ApiError(502, 'compose_config', 'Compose could not determine the project name')
                try:
                    project = validation(json.loads(output)['name'], PROJECT, 'project name')
                except (ValueError, KeyError, TypeError):
                    raise ApiError(502, 'compose_config', 'Compose returned an invalid project name') from None
            job['target'] = project
            if name is None:
                self.docker.claim(source, ('project', project), job['id'])
            members = self.projects(await self.docker.inventory(source)).get(project)
            if members:
                raise ApiError(409, 'exists', 'A Compose project already has this name')
            return await self.up_or_pull(source, project, inputs, 'up')

        key = ('project', name) if name else ('file', str(file))
        return self.docker.submit(source, 'project.create', name or file.name, device, work, key=key, timeout=1800,
                                  file_target=file.name if name is None else None)
