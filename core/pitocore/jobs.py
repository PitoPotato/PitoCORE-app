"""Bounded, audited jobs that outlive the request that started them."""
import asyncio
import logging
import re
import secrets
import time
from contextlib import ExitStack, nullcontext

from .errors import ApiError, missing

ESCAPE = re.compile(r'\x1b(?:\[[0-?]*[ -/]*[@-~]|\][^\x07\x1b]*(?:\x07|\x1b\\))')
OUTPUT_LIMIT = 64 * 1024


def job_output(output):
    plain = ESCAPE.sub('', output).replace('\r\n', '\n').replace('\r', '\n')
    plain = ''.join(c for c in plain if c == '\n' or c.isprintable())
    return plain.encode()[-OUTPUT_LIMIT:].decode(errors='ignore')


class Jobs:
    def __init__(self, state, events, clock=time.time):
        self.state, self.events, self.clock = state, events, clock
        self.jobs, self.tasks, self.targets = {}, {}, {}
        self.working = set()
        self.long_tasks, self.cancelled = set(), set()
        self.closing = False
        self.admit = nullcontext

    def job(self, job_id, output, *, docker=False, files=False):
        entry = self.jobs.get(job_id)
        if entry is None or docker and not entry[1]:
            raise missing('This Docker job does not exist' if docker else 'This job does not exist')
        job, is_docker, file_target = entry
        row = {key: value for key, value in job.items()
               if key != 'output' or output and (not is_docker or docker or files)
               and (not job['kind'].startswith('backup.') or files)}
        if file_target is not None and not (docker or files) and row['target'] == file_target:
            row['target'] = 'Compose project'
        return row

    def notify(self, job, docker, file_target):
        data = {key: job[key] for key in ('id', 'kind', 'target', 'state')}
        shared = data | {'target': 'Compose project'} if file_target is not None and data['target'] == file_target else data
        self.events.publish('job', shared)
        if docker:
            self.events.publish('docker_job', data)

    def claim(self, source, key, job_id, *, docker=False):
        target = (source, *key)
        if target in self.targets:
            label = 'Docker job' if docker else 'job'
            raise ApiError(409, 'busy', f'Another {label} is running for this target')
        self.targets[target] = job_id

    def submit(self, source, kind, target, device, work, *, key, timeout=300, docker=False, file_target=None,
               long=False):
        if self.closing or (bool(self.long_tasks) if long else len(self.tasks) - len(self.long_tasks) >= 4):
            label = 'Docker jobs' if docker else 'jobs'
            raise ApiError(429, 'busy', f'Too many {label} are running')
        job_id = secrets.token_hex(16)
        with ExitStack() as gate:
            gate.enter_context(self.admit())
            self.claim(source, key, job_id, docker=docker)
            permit = gate.pop_all()
        job = dict(id=job_id, source=source, kind=kind, target=target, state='running',
                   output='', started=int(self.clock()), finished=None)
        self.jobs[job_id] = job, docker, file_target
        if long:
            self.long_tasks.add(job_id)
        if len(self.jobs) > 50:
            self.jobs.pop(next(k for k, (row, _, _) in self.jobs.items() if row['state'] != 'running'))
        self.tasks[job_id] = asyncio.create_task(self.finish(job, device, work, timeout, docker, file_target))
        self.tasks[job_id].add_done_callback(lambda _: permit.close())
        self.notify(job, docker, file_target)
        return dict(job)

    def cancel(self, job_id):
        task = self.tasks.get(job_id)
        if task is None or (job_id in self.cancelled) or task.cancelling():
            return False
        self.cancelled.add(job_id)
        if task in self.working:
            task.cancel()
        return True

    @staticmethod
    def progress(job, message):
        job['output'] = job_output(job['output'] + message + '\n')

    async def finish(self, job, device, work, timeout, docker, file_target):
        task = asyncio.current_task()
        self.working.add(task)
        label = 'Docker job' if docker else 'job'
        result, output = 'failed', ''
        try:
            if self.closing or job['id'] in self.cancelled:
                raise asyncio.CancelledError
            async with asyncio.timeout(timeout):
                code, output = await work(job)
                result = 'action_failed' if code else 'ok'
        except ApiError as error:
            result, output = error.code, error.message
        except TimeoutError:
            result, output = 'timeout', f'The {label} timed out'
        except asyncio.CancelledError:
            result = 'cancelled'
            output = 'The core stopped' if self.closing and job['id'] not in self.cancelled else 'The job was cancelled'
        except Exception as error:
            logging.getLogger(__name__).warning('Job failed: %s', type(error).__name__)
            output = f'The {label} failed'
        finally:
            self.working.discard(task)
            action = 'docker.' + job['kind'] if docker else job['kind']
            source, target = job['source'], job['target']
            try:
                await asyncio.to_thread(self.state.audit, device, action,
                                        target if source is None else source + ':' + target, result)
            except Exception:
                result, output = 'audit_failed', f'The {label} result could not be saved to the audit log'
            finally:
                stopped = result == 'cancelled' and job['kind'] == 'backup.run' and job['id'] in self.cancelled
                job.update(state='done' if result == 'ok' or stopped else 'failed', output=job_output(job['output'] + output),
                           finished=int(self.clock()))
                self.notify(job, docker, file_target)
                for target, owner in tuple(self.targets.items()):
                    if owner == job['id']:
                        del self.targets[target]
                self.tasks.pop(job['id'], None)
                self.long_tasks.discard(job['id'])
                self.cancelled.discard(job['id'])

    async def close(self):
        if not self.closing:
            self.closing = True
            for task in self.working:
                if not task.cancelling():
                    task.cancel()
        await asyncio.gather(*self.tasks.values(), return_exceptions=True)
