"""Noninteractive command adapter for the single embedded interpreter.

This is ordinary process-local Python, with the app's filesystem permissions.
It is not a sandbox; authorized host capabilities are exposed solely through
the virtual `subprocess` route for `actell <tool> [<json>]`.
"""
import errno
import io
import json
import os
import runpy
import shlex
import subprocess
import sys
import traceback
import types

import _actell_host

HELP = '''Usage: python3 [-u] [-B] [-V | --version] [-c code | -m module | script.py | -] [args...]
Embedded CPython with preinstalled Pillow and NumPy. No interactive REPL,
package installation, external process spawning, or hard termination guarantee.
Authorized Actell host tools can be invoked via `subprocess.run(["actell", ...])`.
Runs with Actell's app permissions; this is not a code sandbox.
'''

_HOST_INPUT_LIMIT = 4 * 1024 * 1024
_SHELL_META_TOKENS = {'|', '||', '&', '&&', ';', '>', '>>', '<', '<<'}


def _encode_error(tool, code, outcome_kind, message):
    return json.dumps({
        'ok': False,
        'tool': tool,
        'error': {
            'code': code,
            'outcome_kind': outcome_kind,
            'message': message,
            'retryable': False,
        },
    }, sort_keys=True) + '\n'


def _ensure_newline(text):
    if text and not text.endswith('\n'):
        return text + '\n'
    return text


def _normalize_command(args, shell):
    if shell:
        if isinstance(args, (list, tuple)):
            if not args:
                raise OSError(errno.ENOSYS, 'Empty subprocess command.')
            command_str = os.fspath(args[0])
        else:
            command_str = os.fspath(args)
        if not isinstance(command_str, str):
            raise TypeError('shell command must be a string')
        if '`' in command_str or '$(' in command_str:
            raise OSError(errno.ENOSYS, 'Shell substitutions are unsupported; invoke actell with a list of arguments.')
        lexer = shlex.shlex(command_str, posix=True, punctuation_chars=True)
        lexer.whitespace_split = True
        tokens = list(lexer)
        if any(tok in _SHELL_META_TOKENS for tok in tokens):
            raise OSError(errno.ENOSYS, 'Shell pipelines and redirections are unsupported; invoke actell directly.')
        return tokens
    if isinstance(args, (str, bytes, os.PathLike)):
        item = os.fspath(args)
        if isinstance(item, bytes):
            item = item.decode('utf-8')
        return [item]
    tokens = []
    for part in args:
        item = os.fspath(part)
        if isinstance(item, bytes):
            item = item.decode('utf-8')
        tokens.append(str(item))
    return tokens


def _coerce_input(data, is_text, encoding, errors):
    if data is None:
        return None
    if is_text:
        if isinstance(data, str):
            return data
        raise TypeError('input must be a str when text mode is enabled')
    if isinstance(data, (bytes, bytearray, memoryview)):
        return bytes(data).decode(encoding or 'utf-8', errors or 'strict')
    raise TypeError('input must be bytes when text mode is disabled')


def _format_stream(text, is_text, encoding, errors):
    if is_text:
        return text
    return text.encode(encoding or 'utf-8', errors or 'strict')


def _write_target(target, text, is_text, encoding, errors, fallback_stream):
    if target is subprocess.DEVNULL:
        return None
    if target is subprocess.PIPE:
        return _format_stream(text, is_text, encoding, errors)
    if target is None:
        if text:
            fallback_stream.write(text)
            fallback_stream.flush()
        return None
    if hasattr(target, 'write'):
        payload = _format_stream(text, is_text, encoding, errors)
        try:
            target.write(payload)
        except TypeError:
            target.write(text if isinstance(payload, bytes) else text.encode(encoding or 'utf-8', errors or 'replace'))
        if hasattr(target, 'flush'):
            target.flush()
        return None
    raise OSError(errno.ENOSYS, 'Unsupported subprocess stream target in embedded Python.')


def _dispatch_actell(original_args, shell=False, input_data=None, stdin_text=None,
                     cwd=None, timeout=None, is_text=False, encoding=None, errors=None):
    tokens = _normalize_command(original_args, shell=shell)
    if not tokens:
        raise OSError(errno.ENOSYS, 'Empty subprocess command.')
    program = os.path.basename(tokens[0])
    if program != 'actell':
        raise OSError(
            errno.ENOSYS,
            f"Subprocess execution is only available for the 'actell' host CLI in embedded Python (got {tokens[0]!r}).",
        )
    if timeout is not None:
        if isinstance(timeout, bool) or not isinstance(timeout, (int, float)) or timeout <= 0:
            raise ValueError('timeout must be a positive number')
        timeout_seconds = float(timeout)
    else:
        timeout_seconds = 0.0

    rest = tokens[1:]
    if not rest:
        return 2, _encode_error('', 'invalid_arguments', 'validation_failed',
                                'Usage: actell <tool> [<json> | - | --file <path>] | actell --list | actell --help'), ''

    first = rest[0]
    if first in ('--help', '-h'):
        return 0, (
            'Usage: actell <tool> [<json> | - | --file <path>]\n'
            '       actell --list\n'
            'Invoke an authorized Actell host tool and print a JSON response envelope.\n'
        ), ''
    if first in ('--list', '-l'):
        tools = _actell_host.available_tools()
        return 0, json.dumps({'ok': True, 'tools': list(tools)}, sort_keys=True) + '\n', ''

    supplied_stdin = stdin_text if stdin_text is not None else _coerce_input(input_data, is_text, encoding, errors)
    payload = None
    if len(rest) == 1:
        trimmed = (supplied_stdin or '').strip()
        payload = trimmed if trimmed else '{}'
    elif len(rest) == 2:
        if rest[1] == '-':
            trimmed = (supplied_stdin or '').strip()
            payload = trimmed if trimmed else '{}'
        else:
            payload = rest[1]
    elif len(rest) == 3 and rest[1] == '--file':
        base_dir = os.fspath(cwd) if cwd is not None else os.getcwd()
        path = rest[2] if os.path.isabs(rest[2]) else os.path.join(base_dir, rest[2])
        try:
            stat = os.stat(path)
            if stat.st_size > _HOST_INPUT_LIMIT:
                return 2, _encode_error(first, 'invalid_arguments', 'validation_failed',
                                        'Payload file exceeds 4 MiB limit.'), ''
            with open(path, 'r', encoding='utf-8') as stream:
                payload = stream.read()
        except OSError:
            return 2, _encode_error(first, 'invalid_arguments', 'validation_failed',
                                    'Payload file could not be read.'), ''
        except UnicodeDecodeError:
            return 2, _encode_error(first, 'invalid_arguments', 'validation_failed',
                                    'Payload file must be valid UTF-8.'), ''
    else:
        return 2, _encode_error(first, 'invalid_arguments', 'validation_failed',
                                "Expected a single JSON payload argument, '-', or '--file <path>'."), ''

    if len(payload.encode('utf-8')) > _HOST_INPUT_LIMIT:
        return 2, _encode_error(first, 'invalid_arguments', 'validation_failed',
                                'Host tool payload exceeds 4 MiB limit.'), ''

    _actell_host.check_cancelled()
    exit_code, stdout_text, stderr_text, timed_out = _actell_host.invoke(first, payload, timeout_seconds)
    stdout_text = _ensure_newline(stdout_text)
    stderr_text = _ensure_newline(stderr_text)
    if timed_out:
        raise subprocess.TimeoutExpired(
            cmd=original_args,
            timeout=timeout,
            output=_format_stream(stdout_text, is_text, encoding, errors),
            stderr=_format_stream(stderr_text, is_text, encoding, errors),
        )
    return int(exit_code), stdout_text, stderr_text


class _VirtualActellPopen:
    def __init__(self, args, bufsize=-1, executable=None, stdin=None, stdout=None, stderr=None,
                 shell=False, cwd=None, env=None, universal_newlines=None,
                 encoding=None, errors=None, text=None, **_ignored):
        if executable is not None and os.path.basename(os.fspath(executable)) != 'actell':
            raise OSError(errno.ENOSYS, f'Unsupported executable in embedded Python: {executable!r}')
        self.args = args
        self.pid = -1
        self.returncode = None
        self._shell = bool(shell)
        self._cwd = cwd
        self._stdout_target = stdout
        self._stderr_target = stderr
        self._is_text = bool(text or universal_newlines or encoding is not None or errors is not None)
        self._encoding = encoding
        self._errors = errors
        self._executed = False
        self._stdout_text = ''
        self._stderr_text = ''
        self._stdin_buf = None
        self.stdin = None
        self.stdout = None
        self.stderr = None

        # Validate command target immediately so unsupported binaries fail at Popen() time.
        tokens = _normalize_command(args, shell=self._shell)
        if not tokens or os.path.basename(tokens[0]) != 'actell':
            got = tokens[0] if tokens else ''
            raise OSError(
                errno.ENOSYS,
                f"Subprocess execution is only available for the 'actell' host CLI in embedded Python (got {got!r}).",
            )

        if stdin is subprocess.PIPE:
            self._stdin_buf = io.StringIO() if self._is_text else io.BytesIO()
            self.stdin = self._stdin_buf
        else:
            initial_stdin = None
            if stdin is not None and stdin is not subprocess.DEVNULL and hasattr(stdin, 'read'):
                raw = stdin.read()
                initial_stdin = raw if isinstance(raw, str) else raw.decode(encoding or 'utf-8', errors or 'strict')
            self._run_once(stdin_text=initial_stdin, timeout=None)

    def _run_once(self, stdin_text=None, timeout=None):
        if self._executed:
            return
        self._executed = True
        code, out_text, err_text = _dispatch_actell(
            self.args,
            shell=self._shell,
            stdin_text=stdin_text,
            cwd=self._cwd,
            timeout=timeout,
            is_text=self._is_text,
            encoding=self._encoding,
            errors=self._errors,
        )
        self.returncode = code
        if self._stderr_target is subprocess.STDOUT:
            out_text = out_text + err_text
            err_text = ''
        self._stdout_text = out_text
        self._stderr_text = err_text
        if self._stdout_target is subprocess.PIPE:
            val = _format_stream(out_text, self._is_text, self._encoding, self._errors)
            self.stdout = io.StringIO(val) if self._is_text else io.BytesIO(val)
        else:
            _write_target(self._stdout_target, out_text, self._is_text, self._encoding, self._errors, sys.stdout)
        if self._stderr_target is subprocess.PIPE:
            val = _format_stream(err_text, self._is_text, self._encoding, self._errors)
            self.stderr = io.StringIO(val) if self._is_text else io.BytesIO(val)
        elif self._stderr_target is not subprocess.STDOUT:
            _write_target(self._stderr_target, err_text, self._is_text, self._encoding, self._errors, sys.stderr)

    def communicate(self, input=None, timeout=None):
        if not self._executed:
            buffered = None
            if self._stdin_buf is not None:
                raw = self._stdin_buf.getvalue()
                if raw:
                    buffered = raw if isinstance(raw, str) else raw.decode(self._encoding or 'utf-8', self._errors or 'strict')
            explicit = _coerce_input(input, self._is_text, self._encoding, self._errors)
            self._run_once(stdin_text=explicit if explicit is not None else buffered, timeout=timeout)
        out = self.stdout.read() if self.stdout is not None else None
        err = self.stderr.read() if self.stderr is not None else None
        return out, err

    def wait(self, timeout=None):
        if not self._executed:
            buffered = None
            if self._stdin_buf is not None:
                raw = self._stdin_buf.getvalue()
                if raw:
                    buffered = raw if isinstance(raw, str) else raw.decode(self._encoding or 'utf-8', self._errors or 'strict')
            self._run_once(stdin_text=buffered, timeout=timeout)
        return self.returncode

    def poll(self):
        return self.returncode

    def terminate(self):
        pass

    def kill(self):
        pass

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc_val, exc_tb):
        if not self._executed and exc_type is None:
            self.wait()
        for stream in (self.stdin, self.stdout, self.stderr):
            if stream is not None:
                try:
                    stream.close()
                except OSError:
                    pass
        return False


def _virtual_subprocess_run(*popenargs, input=None, capture_output=False, timeout=None, check=False, **kwargs):
    if not popenargs:
        if 'args' not in kwargs:
            raise TypeError("run() missing 1 required positional argument: 'args'")
        original_args = kwargs.pop('args')
    else:
        original_args = popenargs[0]
    if capture_output:
        if kwargs.get('stdout') is not None or kwargs.get('stderr') is not None:
            raise ValueError('stdout and stderr arguments may not be used with capture_output.')
        kwargs['stdout'] = subprocess.PIPE
        kwargs['stderr'] = subprocess.PIPE
    if input is not None and kwargs.get('stdin') is not None:
        raise ValueError('stdin and input arguments may not both be used.')

    shell = bool(kwargs.get('shell', False))
    cwd = kwargs.get('cwd')
    stdout_target = kwargs.get('stdout')
    stderr_target = kwargs.get('stderr')
    encoding = kwargs.get('encoding')
    errors = kwargs.get('errors')
    is_text = bool(kwargs.get('text') or kwargs.get('universal_newlines') or encoding is not None or errors is not None)
    stdin_obj = kwargs.get('stdin')
    stdin_text = None
    if input is None and stdin_obj is not None and stdin_obj is not subprocess.DEVNULL and hasattr(stdin_obj, 'read'):
        raw = stdin_obj.read()
        stdin_text = raw if isinstance(raw, str) else raw.decode(encoding or 'utf-8', errors or 'strict')

    code, out_text, err_text = _dispatch_actell(
        original_args,
        shell=shell,
        input_data=input,
        stdin_text=stdin_text,
        cwd=cwd,
        timeout=timeout,
        is_text=is_text,
        encoding=encoding,
        errors=errors,
    )
    if stderr_target is subprocess.STDOUT:
        out_text = out_text + err_text
        err_text = ''
    out_val = _write_target(stdout_target, out_text, is_text, encoding, errors, sys.stdout)
    err_val = None if stderr_target is subprocess.STDOUT else _write_target(stderr_target, err_text, is_text, encoding, errors, sys.stderr)
    completed = subprocess.CompletedProcess(original_args, code, out_val, err_val)
    if check and code != 0:
        raise subprocess.CalledProcessError(code, original_args, output=out_val, stderr=err_val)
    return completed


def _virtual_subprocess_call(*popenargs, timeout=None, **kwargs):
    return _virtual_subprocess_run(*popenargs, timeout=timeout, **kwargs).returncode


def _virtual_subprocess_check_call(*popenargs, **kwargs):
    return _virtual_subprocess_run(*popenargs, check=True, **kwargs).returncode


def _virtual_subprocess_check_output(*popenargs, timeout=None, **kwargs):
    if 'stdout' in kwargs:
        raise ValueError('stdout argument not allowed, it will be overridden.')
    return _virtual_subprocess_run(*popenargs, stdout=subprocess.PIPE, timeout=timeout, check=True, **kwargs).stdout


def _execute(arguments, stdin, stdout):
    args = list(arguments[1:])
    while args and args[0] in ('-u', '-B'):
        args.pop(0)
    if args and args[0] in ('-V', '--version'):
        stdout.write('Python ' + sys.version.split()[0] + '\n')
        return 0
    if args and args[0] in ('-h', '--help'):
        stdout.write(HELP)
        return 0
    if not args:
        raise ValueError('Interactive Python is unavailable; provide a script, -c, -m or -.')
    mode = args.pop(0)
    main = types.ModuleType('__main__')
    sys.modules['__main__'] = main
    namespace = main.__dict__
    namespace.update(__package__=None, __spec__=None, __builtins__=__builtins__)
    if mode in ('-c', '-m'):
        if not args:
            raise ValueError(mode + ' requires an argument')
        source = args.pop(0)
        sys.argv = [source if mode == '-m' else '-c', *args]
        sys.path.insert(0, os.getcwd())
        if mode == '-m':
            if source == 'pip' or source.startswith('pip.'):
                raise ValueError('Package installation is unavailable; dependencies are bundled at build time.')
            runpy.run_module(source, run_name='__main__', alter_sys=True)
        else:
            exec(compile(source, '<string>', 'exec'), namespace, namespace)
    elif mode == '-':
        sys.argv = ['-', *args]
        sys.path.insert(0, os.getcwd())
        exec(compile(stdin.read(), '<stdin>', 'exec'), namespace, namespace)
    elif mode.startswith('-'):
        raise ValueError('Unsupported Python option: ' + mode)
    else:
        path = os.path.abspath(mode)
        sys.argv = [mode, *args]
        sys.path.insert(0, os.path.dirname(path))
        namespace['__file__'] = path
        with open(path, 'rb') as stream:
            code = compile(stream.read(), path, 'exec')
        exec(code, namespace, namespace)
    return 0


def run(arguments, input_fd, output_fd, error_fd, directory):
    # dup once more: this layer owns wrappers, the host owns the passed FDs.
    streams = []
    old = (sys.argv, sys.path[:], sys.stdin, sys.stdout, sys.stderr,
           sys.__stdin__, sys.__stdout__, sys.__stderr__, sys.gettrace(), os.getcwd())
    old_subprocess = (
        subprocess.run,
        subprocess.Popen,
        subprocess.call,
        subprocess.check_call,
        subprocess.check_output,
    )
    environment = dict(os.environ)
    main_module = sys.modules.get('__main__')
    try:
        for fd, mode in ((input_fd, 'rb'), (output_fd, 'wb'), (error_fd, 'wb')):
            raw = os.fdopen(os.dup(fd), mode, buffering=0)
            streams.append(io.TextIOWrapper(raw, encoding='utf-8', errors='replace',
                                           line_buffering=True, write_through=True))
        sys.stdin, sys.stdout, sys.stderr = streams
        sys.__stdin__, sys.__stdout__, sys.__stderr__ = streams
        os.chdir(directory)
        subprocess.run = _virtual_subprocess_run
        subprocess.Popen = _VirtualActellPopen
        subprocess.call = _virtual_subprocess_call
        subprocess.check_call = _virtual_subprocess_check_call
        subprocess.check_output = _virtual_subprocess_check_output
        _actell_host.check_cancelled()
        _actell_host.enable_trace()
        return _execute(arguments, streams[0], streams[1])
    except SystemExit as error:
        if error.code is None:
            return 0
        if isinstance(error.code, int):
            return error.code & 255
        print(error.code, file=sys.stderr)
        return 1
    except KeyboardInterrupt:
        print('Python command cancelled.', file=sys.stderr)
        return 130
    except BaseException:
        traceback.print_exc(file=sys.stderr)
        return 1
    finally:
        sys.settrace(None)
        (subprocess.run, subprocess.Popen, subprocess.call,
         subprocess.check_call, subprocess.check_output) = old_subprocess
        for stream in streams:
            try:
                stream.close()
            except (OSError, ValueError):
                pass
        (sys.argv, path, sys.stdin, sys.stdout, sys.stderr,
         sys.__stdin__, sys.__stdout__, sys.__stderr__, trace, cwd) = old
        sys.path[:] = path
        if main_module is None:
            sys.modules.pop('__main__', None)
        else:
            sys.modules['__main__'] = main_module
        os.chdir(cwd)
        for key in set(os.environ) | set(environment):
            if key not in environment:
                os.environ.pop(key, None)
            elif os.environ.get(key) != environment[key]:
                os.environ[key] = environment[key]
        sys.settrace(trace)
