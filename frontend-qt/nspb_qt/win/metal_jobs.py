"""Bound Windows Metal shader jobs without changing the engine's other subprocesses."""
import os
import shutil
import subprocess
import sys
import threading
import time


_IS_WINDOWS = os.name == 'nt'
_TIMEOUT = {'metal': 120, 'metallib': 30}
_ATTEMPTS = 4


def _taskkill_exe() -> str:
    found = shutil.which('taskkill')
    if found:
        return found
    sysroot = os.environ.get('SystemRoot') or os.environ.get('WINDIR') or r'C:\Windows'
    return os.path.join(sysroot, 'System32', 'taskkill.exe')


def _kill_tree(proc):
    # The SDK bin wrapper waits for a versioned executable. Killing only the wrapper
    # can leave that child holding the output file and redirected pipes across retries.
    if proc.poll() is None:
        try:
            subprocess.run([_taskkill_exe(), '/PID', str(proc.pid), '/T', '/F'],
                           check=True, timeout=10,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                           creationflags=getattr(subprocess, 'CREATE_NO_WINDOW', 0))
        except (OSError, subprocess.SubprocessError):
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=5)
                raise  # Do not race a possibly live child by retrying its output.
    proc.communicate(timeout=5)


def _tool(args):
    if not isinstance(args, (tuple, list)) or '-o' not in args[:-1]:
        return None
    tool = os.fsdecode(args[0]).replace('\\', '/').rsplit('/', 1)[-1].lower().removesuffix('.exe')
    if tool == 'xcrun' and len(args) > 3 and args[1] in ('-sdk', '--sdk'):
        tool = args[3]
    return tool if tool in _TIMEOUT else None


def wrap_unlink(original):
    """Retry Windows sharing violations only for dmsh's disposable shader inputs."""
    if not _IS_WINDOWS:
        return original

    def unlink(path, *args, **kwargs):
        try:
            return original(path, *args, **kwargs)
        except PermissionError as exc:
            if getattr(exc, 'winerror', None) != 32:
                raise
            name = os.fsdecode(path)
            parent = os.path.basename(os.path.dirname(name))
            if not parent.startswith('dmsh_') or not name.endswith(('.metal', '.air')):
                raise
        for attempt in range(20):
            time.sleep(min(0.05 * (attempt + 1), 0.5))
            try:
                return original(path, *args, **kwargs)
            except PermissionError as exc:
                if getattr(exc, 'winerror', None) != 32 or attempt == 19:
                    raise
    return unlink


def wrap_spawn(original, spawn_lock=None):
    if not _IS_WINDOWS:
        return original
    if spawn_lock is None:
        spawn_lock = threading.Lock()

    def spawn(args, **kwargs):
        tool = _tool(args)
        if not tool or kwargs.get('timeout') is not None or kwargs.get('input') is not None:
            return original(args, **kwargs)
        source = kwargs.get('stdin')
        if source is not None and not (hasattr(source, 'seekable') and source.seekable()):
            return original(args, **kwargs)
        start = source.tell() if source is not None else None
        check = kwargs.pop('check', False)
        kwargs.pop('input', None)
        kwargs.pop('timeout', None)
        if kwargs.pop('capture_output', False):
            if kwargs.get('stdout') is not None or kwargs.get('stderr') is not None:
                raise ValueError('stdout and stderr cannot be used with capture_output')
            kwargs['stdout'] = kwargs['stderr'] = subprocess.PIPE
        # The engine normally uses close_fds=False for macOS posix_spawn. On Windows
        # concurrent tools should inherit only their own standard handles.
        kwargs['close_fds'] = True
        timeout = _TIMEOUT[tool]
        for attempt in range(1, _ATTEMPTS + 1):
            # Share dmsh_pch's lock with translator launches. Their close_fds=False
            # can otherwise inherit the temporary stdin handle while Popen duplicates it.
            with spawn_lock:
                proc = subprocess.Popen(args, **kwargs)
            try:
                stdout, stderr = proc.communicate(timeout=timeout)
            except subprocess.TimeoutExpired:
                print(f'{tool} PID {proc.pid} timed out after {timeout}s '
                      f'({attempt}/{_ATTEMPTS}): {args[args.index("-o") + 1]}',
                      file=sys.stderr, flush=True)
                _kill_tree(proc)
                if attempt == _ATTEMPTS:
                    raise
                if source is not None:
                    source.seek(start)
                continue
            except BaseException:
                _kill_tree(proc)
                raise
            result = subprocess.CompletedProcess(args, proc.returncode, stdout, stderr)
            if check:
                result.check_returncode()
            return result
    return spawn
