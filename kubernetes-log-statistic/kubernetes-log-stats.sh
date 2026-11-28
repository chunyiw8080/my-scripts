#!/usr/bin/env bash
# Read-only Kubernetes log statistics. Bash 3.2+ and Python 3.6+.
set -Eeuo pipefail
command -v python3 >/dev/null 2>&1 || { printf 'ERROR: python3 is required.\n' >&2; exit 1; }
python3 -u - "$@" <<'PY'
import argparse
import datetime
import json
import shutil
import subprocess
import sys
import threading


def positive(value):
    try:
        number = int(value)
    except ValueError:
        raise argparse.ArgumentTypeError('must be a positive integer')
    if not 1 <= number <= 2147483647:
        raise argparse.ArgumentTypeError('must be between 1 and 2147483647')
    return number


parser = argparse.ArgumentParser(
    prog='kubernetes-log-stats.sh',
    description='Read-only log volume statistics; log content is never saved to disk.',
    epilog='Example: %(prog)s -t deployment -n frontend auth-controller2 -N cpaas-system -s 300')
parser.add_argument('-t', '--type', required=True,
                    choices=['namespace', 'deployment', 'statefulset', 'daemonset', 'pod'])
parser.add_argument('-n', '--name', required=True, nargs='+', action='append',
                    help='one namespace, or multiple workload/Pod names; commas and repeated -n are accepted')
parser.add_argument('-N', '--namespace', help='namespace for non-namespace targets; defaults to current context namespace')
parser.add_argument('-s', '--seconds', type=positive, default=300, help='lookback seconds (default: 300)')
parser.add_argument('--limit-bytes', type=positive, help='optional per-container response byte limit; results may be truncated')
parser.add_argument('--request-timeout', type=positive, default=30, help='per-request timeout in seconds (default: 30)')
args = parser.parse_args()
names = list(dict.fromkeys(name for group in args.name for token in group for name in token.split(',') if name))
if not names or any(name.startswith('-') or '/' in name or any(c.isspace() for c in name) for name in names):
    parser.error('provide valid resource names without resource prefixes')
if args.type == 'namespace' and len(names) != 1:
    parser.error('only one namespace may be queried per invocation')
if args.type == 'namespace' and args.namespace:
    parser.error('-N applies only to deployment, statefulset, daemonset or pod targets')
if not shutil.which('kubectl'):
    parser.exit(1, 'ERROR: kubectl is required.\n')


class ReadError(Exception):
    pass


def query(parts):
    command = ['kubectl', '--request-timeout={}s'.format(args.request_timeout)] + parts
    result = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if result.returncode:
        raise ReadError(result.stderr.decode('utf-8', 'replace').strip() or 'kubectl request failed')
    if result.stderr:
        print(result.stderr.decode('utf-8', 'replace').strip(), file=sys.stderr)
    return result.stdout


def get_json(namespace, resource, name=None):
    parts = ['-n', namespace, 'get', resource]
    if name:
        parts.append(name)
    return json.loads(query(parts + ['-o', 'json']))


def controller_uid(obj):
    return next((owner['uid'] for owner in obj['metadata'].get('ownerReferences', [])
                 if owner.get('controller')), None)


def targets(namespace, name):
    if args.type == 'namespace':
        query(['get', 'namespace', name, '-o', 'name'])
        return get_json(namespace, 'pods')['items']
    resource = get_json(namespace, args.type, name)
    if args.type == 'pod':
        return [resource]
    uid = resource['metadata']['uid']
    owners = {uid}
    if args.type == 'deployment':
        # Follow controller UIDs, including old ReplicaSets during rollouts.
        owners = {rs['metadata']['uid'] for rs in get_json(namespace, 'replicasets')['items']
                  if controller_uid(rs) == uid}
    return [pod for pod in get_json(namespace, 'pods')['items'] if controller_uid(pod) in owners]


def count_logs(namespace, pod, container):
    command = ['kubectl', '-n', namespace, 'logs', pod, '-c', container,
               '--since={}s'.format(args.seconds), '--tail=-1',
               '--request-timeout={}s'.format(args.request_timeout)]
    if args.limit_bytes:
        command.append('--limit-bytes={}'.format(args.limit_bytes))
    process = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    errors = bytearray()

    def drain_errors():
        while True:
            chunk = process.stderr.read(4096)
            if not chunk:
                break
            errors.extend(chunk)
            del errors[:-65536]

    reader = threading.Thread(target=drain_errors, daemon=True)
    reader.start()
    lines = size = 0
    last = b''
    try:
        while True:
            chunk = process.stdout.read(65536)
            if not chunk:
                break
            size += len(chunk)
            lines += chunk.count(b'\n')
            last = chunk[-1:]
        code = process.wait()
    finally:
        if process.poll() is None:
            process.kill()
        process.wait()
        reader.join()
        process.stdout.close()
        process.stderr.close()
    if code:
        raise ReadError(errors.decode('utf-8', 'replace').strip() or 'kubectl logs failed')
    if errors:
        print(errors.decode('utf-8', 'replace').strip(), file=sys.stderr)
    return lines + int(bool(last) and last != b'\n'), size


def main():
    print('Version: 2026.11.28.1 (unbuffered per-container output)', flush=True)
    context = query(['config', 'current-context']).decode().strip()
    namespace = names[0] if args.type == 'namespace' else args.namespace
    if args.type != 'namespace' and not namespace:
        namespace = query(['config', 'view', '--minify', '-o', 'jsonpath={.contexts[0].context.namespace}']).decode().strip() or 'default'
    print('Context: {}\nType: {}\nNames: {}\nLookback: {} seconds per container'.format(
        context, args.type, ', '.join(names), args.seconds), flush=True)
    print('Namespace: {}'.format(namespace))
    if args.limit_bytes:
        print('WARNING: Byte limit enabled. Results may be truncated; rates are lower bounds.')
    print('Mode: sequential reads, 64 KiB log chunks, no log files\n')
    print('Collecting log statistics...', flush=True)
    plan = []
    summaries = []
    seen = set()
    failed = total_lines = total_bytes = total_ok = 0
    for name in names:
        ns = name if args.type == 'namespace' else namespace
        try:
            pods = targets(ns, name)
        except ReadError as error:
            failed += 1
            print('ERROR: {}/{}: {}'.format(ns, name, error), file=sys.stderr)
            continue
        plan.append((ns, name, pods))

    # Determine name widths from metadata before reading any logs.
    # Numeric columns reserve enough space for practical log volume counters.
    pod_width = max([len('POD')] + [len(pod['metadata']['name'])
                    for _, _, pods in plan for pod in pods])
    row_format = '{:<7}  {:>12}  {:>16}  {:<' + str(pod_width) + '}  {}'

    def print_row(status, lines, size, pod, container):
        print(row_format.format(status, lines, size, pod, container), flush=True)

    print()
    print_row('STATUS', 'LINES', 'BYTES', 'POD', 'CONTAINER')
    for ns, name, pods in plan:
        target_lines = target_bytes = target_ok = target_failed = matched = 0
        for pod in sorted(pods, key=lambda item: item['metadata']['name']):
            pod_name = pod['metadata']['name']
            for container in pod.get('spec', {}).get('containers', []):
                container_name = container['name']
                matched += 1
                key = (ns, pod['metadata']['uid'], container_name)
                if key in seen:
                    continue
                seen.add(key)
                try:
                    lines, size = count_logs(ns, pod_name, container_name)
                    target_lines += lines
                    target_bytes += size
                    target_ok += 1
                    status = 'LIMITED' if args.limit_bytes else 'OK'
                    print_row(status, lines, size, pod_name, container_name)
                except ReadError as error:
                    target_failed += 1
                    print_row('ERROR', '-', '-', pod_name, container_name)
                    print('ERROR: {}/{}/{}: {}'.format(ns, pod_name, container_name, error), file=sys.stderr)
        if not matched:
            print('INFO: No regular containers found for {}/{}.'.format(ns, name))
        summaries.append('Target {}/{}: {} lines, {} bytes, {} successful, {} failed'.format(
            ns, name, target_lines, target_bytes, target_ok, target_failed))
        total_lines += target_lines
        total_bytes += target_bytes
        total_ok += target_ok
        failed += target_failed
    print()
    for summary in summaries:
        print(summary)
    print('\nSummary (successful reads only; duplicate containers counted once)')
    print('Successful containers: {}\nFailed reads/targets: {}'.format(total_ok, failed))
    print('Total lines: {}\nTotal bytes: {}\nTotal KiB: {:.2f}'.format(total_lines, total_bytes, total_bytes / 1024))
    print('Average lines/second: {:.3f}\nAverage KiB/second: {:.3f}'.format(
        total_lines / args.seconds, total_bytes / 1024 / args.seconds))
    print('\nNotes: Per-container windows differ slightly because reads are sequential.\n'
          'Only retained stdout/stderr logs of current regular containers are included.\n'
          'Restarts, rotation and deleted Pods can leave historical gaps; file-only logs are excluded.\n'
          'Lines are not necessarily Vector events. Rates do not measure delivery latency.')
    if failed:
        print('WARNING: Incomplete results. Failed reads are not zero-log containers.', file=sys.stderr)
    return 2 if failed else 0


try:
    sys.exit(main())
except ReadError as error:
    print('ERROR: {}'.format(error), file=sys.stderr)
    sys.exit(1)
except KeyboardInterrupt:
    print('\nInterrupted.', file=sys.stderr)
    sys.exit(130)
except (OSError, ValueError, KeyError) as error:
    print('ERROR: {}'.format(error), file=sys.stderr)
    sys.exit(1)
PY
