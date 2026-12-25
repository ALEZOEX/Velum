"""Measure the existing Linux network fixture in its private PID and network namespaces."""
from collections import Counter
import os
from pathlib import Path
import time


def client_workers(daemon_pid, proc):
    # The fixture is PID 1. Include the supervisor's children and any orphans
    # adopted by the fixture, but exclude the servers in the peer network.
    client = os.readlink(proc / 'self/ns/net')
    workers = 0
    for process in proc.iterdir():
        if not process.name.isdecimal() or int(process.name) in (1, daemon_pid):
            continue
        try:
            workers += os.readlink(process / 'ns/net') == client
        except FileNotFoundError:
            # An unreaped process has lost its namespace link but still has stat.
            workers += (process / 'stat').exists()
    return workers


def descriptor_ids(proc):
    # Avoid recording filenames, command lines or socket endpoints. Duplicates
    # matter, and fd numbers alone can be reused by an entirely different file.
    stats = (entry.stat() for entry in (proc / 'fd').iterdir())
    return Counter((st.st_dev, st.st_ino) for st in stats)


def settled(sample, proc, baseline=None, timeout=8):
    deadline = time.monotonic() + timeout
    previous = None
    while True:
        mark = sample()
        try:
            current = descriptor_ids(proc)
        except FileNotFoundError:  # e.g. an HTTP socket closed while reading /proc
            current = None
        if (current is not None and sum(current.values()) == mark['fds']
                and not mark['workers'] and (baseline is None or not current - baseline)):
            if previous == current:
                return mark, current
            previous = current
        else:
            previous = None
        if time.monotonic() >= deadline:
            raise AssertionError(f"Unsettled disconnect: workers={mark['workers']}, fds={mark['fds']}, "
                                 f"baseline_fds={sum(baseline.values()) if baseline is not None else 'pending'}")
        time.sleep(.1)


def measure(daemon, resources, switch, disconnect, vision, xhttp, cycles, *, proc_root=Path('/proc')):
    """Start and finish disconnected after the fixture's regular switch tests."""
    if os.getpid() != 1:
        raise RuntimeError('Soak measurements require the private PID namespace')
    proc = proc_root / str(daemon.pid)
    started = time.monotonic()

    def sample():
        return {**resources(daemon), 'threads': len(list((proc / 'task').iterdir())),
                'workers': client_workers(daemon.pid, proc_root),
                'elapsed_ms': round((time.monotonic() - started) * 1000)}

    initial, baseline = settled(sample, proc)
    marks = [{'cycle': 0, 'phase': 'idle', **initial}]
    for cycle in range(1, cycles + 1):
        for kind, uri in [('vision', vision), ('xhttp', xhttp)]:
            switch(uri, f'soak-{cycle}-{kind}')
            marks.append({'cycle': cycle, 'phase': kind, **sample()})
        disconnect()
        idle, _ = settled(sample, proc, baseline)
        marks.append({'cycle': cycle, 'phase': 'idle', **idle})

    # Go may retain heap pages or OS threads. Report changes without imposing
    # a machine-dependent threshold or confusing threads with goroutines.
    delta = {key: marks[-1][key] - initial[key] for key in ('rss_kib', 'threads', 'fds', 'workers')}
    return {'cycles': cycles, 'kernel': os.uname().release, 'arch': os.uname().machine,
            'samples': marks, 'idle_delta': delta}
