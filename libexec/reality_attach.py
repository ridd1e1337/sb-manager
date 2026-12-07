#!/usr/bin/env python3
# Shared with xraymanager: edit this file in the sbmanager repository only, then run ./sync-shared.sh.
"""Attach a REALITY fallback listener to the websites the host already runs.

The web server keeps TCP/443 for everybody it already serves. A second,
loopback-only listener (PROXY protocol, so sites see the real client address)
receives what the REALITY node does not authenticate:

* websites that are not behind Cloudflare: served normally;
* the camouflage domain: served normally;
* websites behind Cloudflare and unknown names: never get their certificate.

Every edit is journaled and marked so detach removes exactly what was added.
"""
import glob
import ipaddress
import json
import os
from pathlib import Path
import socket
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from website_mux import Journal, atomic, edits, fail, parse, read_json, write_json  # noqa: E402

TAG = os.environ.get('SBM_REALITY_TAG', 'xray-manager')
BEGIN = f'# {TAG} reality-origin begin'
END = f'# {TAG} reality-origin end'


# --------------------------------------------------------------------------
# Caddyfile discovery


def caddy_files(main):
    """Yield (path, text, nodes) for the main file and every top-level import."""
    seen = set()

    def visit(path):
        path = Path(path).resolve()
        if path in seen or not path.is_file():
            return
        seen.add(path)
        text = path.read_text()
        nodes = parse(text, 'caddy')
        yield path, text, nodes
        for node in nodes:
            words = node['words']
            if words[:1] == ['import'] and 'children' not in node and len(words) == 2:
                pattern = words[1]
                if not os.path.isabs(pattern):
                    pattern = str(path.parent / pattern)
                for match in sorted(glob.glob(pattern)):
                    yield from visit(match)

    yield from visit(main)


def caddy_site_names(words):
    """HTTPS host names of a site block address list, or None when not a site."""
    names = []
    for word in words:
        for part in word.split(','):
            part = part.strip().lower()
            if not part:
                continue
            scheme = ''
            if '://' in part:
                scheme, part = part.split('://', 1)
            host, _, port = part.partition(':')
            if scheme == 'http' or port == '80':
                continue
            if port and port != '443':
                continue
            if not host or host.startswith('*') or host.replace('.', '').isdigit():
                continue
            names.append(host)
    return names


def caddy_sites(main):
    sites = []
    for path, text, nodes in caddy_files(main):
        for node in nodes:
            words = node['words']
            if 'children' not in node or not words or words[0].startswith('(') or words[0].startswith('&('):
                continue
            names = caddy_site_names(words)
            if names:
                sites.append({'file': str(path), 'names': names, 'start': node['start'], 'open': node['open']})
    return sites


# --------------------------------------------------------------------------
# Nginx discovery


def nginx_public_443(args):
    if not args:
        return False
    address = args[0]
    host, _, port = address.rpartition(':')
    if not _:
        host, port = '', address
    if port != '443' or 'ssl' not in args[1:]:
        return False
    return host.strip('[]') not in ('127.0.0.1', '::1', 'localhost')


def nginx_names(words):
    names = []
    for word in words:
        word = word.lower()
        if (not word or word == '_' or word[0] in '~*.' or '$' in word or '*' in word
                or word.replace('.', '').isdigit() or ':' in word):
            continue
        names.append(word)
    return names


def nginx_sites(main):
    """Server blocks answering HTTPS on public 443, and the main http block."""
    main = Path(main).resolve()
    sites, http, seen = [], [], set()

    def read(path, ctx):
        path = Path(path).resolve()
        if path in seen or len(seen) > 512:
            fail('Nginx include 循环或文件过多')
        seen.add(path)
        text = path.read_text()
        walk(parse(text, 'nginx'), ctx, path, text)
        seen.discard(path)

    def walk(nodes, ctx, path, text):
        for node in nodes:
            words = node['words']
            if words[:1] == ['include'] and 'children' not in node and len(words) == 2:
                if '$' in words[1]:
                    fail('Nginx 动态 include 无法处理')
                pattern = words[1] if os.path.isabs(words[1]) else str(main.parent / words[1])
                for match in sorted(glob.glob(pattern)):
                    read(match, ctx)
            elif 'children' in node:
                if words == ['http'] and ctx == ():
                    http.append({'file': str(path), 'node': node})
                if words == ['server'] and ctx == ('http',):
                    children = node['children']
                    listens = [c['words'][1:] for c in children if c['words'][:1] == ['listen']]
                    if any(nginx_public_443(l) for l in listens):
                        names = []
                        for c in children:
                            if c['words'][:1] == ['server_name']:
                                names += nginx_names(c['words'][1:])
                        realip = any(c['words'][:1] in (['real_ip_header'], ['set_real_ip_from']) for c in children)
                        if names:
                            sites.append({'file': str(path), 'names': names, 'start': node['start'],
                                          'open': node['open'], 'close': node['close'], 'realip': realip})
                walk(node['children'], ctx + (words[0] if words else '',), path, text)

    read(main, ())
    return sites, http


# --------------------------------------------------------------------------
# Cloudflare classification


def load_ranges(files):
    nets = []
    for name in files:
        for line in Path(name).read_text().split():
            nets.append(ipaddress.ip_network(line.strip()))
    return nets


def classify(name, nets, own):
    """cloudflare: only Cloudflare addresses; local: points at this server;
    elsewhere: another server; unresolved: no address."""
    try:
        infos = socket.getaddrinfo(name, 443, proto=socket.IPPROTO_TCP)
    except socket.gaierror:
        return 'unresolved'
    addresses = {ipaddress.ip_address(info[4][0].split('%')[0]) for info in infos}
    if not addresses:
        return 'unresolved'
    if all(any(a in n for n in nets) for a in addresses):
        return 'cloudflare'
    if addresses & own:
        return 'local'
    return 'elsewhere'


def scan(server, main, own, ranges):
    if server not in ('caddy', 'nginx'):
        fail('只支持 Caddy 或 Nginx 网站')
    nets = load_ranges(ranges)
    own = {ipaddress.ip_address(a) for a in own.split(',') if a}
    result = []
    for site in (caddy_sites(main) if server == 'caddy' else nginx_sites(main)[0]):
        result.append({'file': site['file'], 'names': [
            {'name': n, 'kind': classify(n, nets, own)} for n in site['names']]})
    return result


# --------------------------------------------------------------------------
# Caddy plan


def caddy_global_text(port, indent='\t'):
    i = indent
    return (f'{i}{BEGIN}\n'
            f'{i}servers :{port} {{\n'
            f'{i}\tlistener_wrappers {{\n'
            f'{i}\t\tproxy_protocol {{\n'
            f'{i}\t\t\tallow 127.0.0.1/32 ::1/128\n'
            f'{i}\t\t}}\n'
            f'{i}\t\ttls\n'
            f'{i}\t}}\n'
            f'{i}\tprotocols h1 h2\n'
            f'{i}}}\n'
            f'{i}{END}\n')


def caddy_own_file(port, camouflage, redirect, deny, cert, key):
    lines = [f'# Managed by {TAG} (reality attach). Reached only through the REALITY node.', '']
    if camouflage:
        body = f'\tredir {redirect}{{uri}} 308' if redirect else '\trespond "Not Found" 404'
        # HTTP-01 (port 80, same Caddy) and TLS-ALPN (443 through the node) both work.
        lines += [f'{camouflage}:{port} {{', body, '}', '']
    if deny:
        # A manual certificate pins these names to a meaningless self-signed
        # certificate on this listener only; their real ones stay on :443.
        lines += [', '.join(f'{name}:{port}' for name in deny) + ' {', f'\ttls {cert} {key}', '\tabort', '}', '']
    return '\n'.join(lines)


def caddy_apply(main, port, webdir, journal_dir, camouflage, redirect, direct, deny, binary):
    main = Path(main).resolve()
    webdir = Path(webdir)
    journal = Journal(journal_dir)
    header_edits = []
    try:
        text = main.read_text()
        if BEGIN in text:
            fail('Caddyfile 里已经有本功能的配置，请先解除')
        nodes = parse(text, 'caddy')
        global_node = next((n for n in nodes if 'children' in n and not n['words']), None)
        if global_node is not None:
            for child in global_node['children']:
                words = child['words']
                if words[:1] == ['default_bind']:
                    fail('Caddy 全局设置了 default_bind，本机回落入口无法保证只走 127.0.0.1，需手动处理')
                if words[:1] == ['servers'] and len(words) > 1 and words[1].endswith(f':{port}'):
                    fail('Caddy 已为该端口设置 servers')
        changes = []
        if global_node is not None:
            close = global_node['close']
            line_start = text.rfind('\n', 0, close) + 1
            changes.append((line_start, line_start, caddy_global_text(port)))
        else:
            changes.append((0, 0, f'{BEGIN}\n{{\n{caddy_global_text(port)}}}\n{END}\n\n'))
        own = webdir / 'sites.caddy'
        tail = '' if text.endswith('\n') else '\n'
        changes.append((len(text), len(text), f'{tail}\n{BEGIN}\nimport {own}\n{END}\n'))

        # Direct (non-Cloudflare) sites also answer on the fallback port.
        by_file = {}
        for site in caddy_sites(main):
            names = [n for n in site['names'] if n in direct]
            if names:
                by_file.setdefault(site['file'], []).append((site, names))
        files = {str(main): edits(text, changes)}
        for name, items in by_file.items():
            # Offsets refer to the original text of each file.
            source = text if name == str(main) else Path(name).read_text()
            local = list(changes) if name == str(main) else []
            for site, names in items:
                header = source[site['start']:site['open']]
                stripped = header.rstrip()
                if not stripped.endswith('{'):
                    fail('无法识别 Caddy 站点地址行：' + name)
                new = stripped[:-1].rstrip() + ', ' + ', '.join(f'{n}:{port}' for n in names) + ' {' + header[len(stripped):]
                local.append((site['start'], site['open'], new))
                header_edits.append({'file': name, 'before': header, 'after': new})
            files[name] = edits(source, local)

        webdir.mkdir(parents=True, exist_ok=True)
        os.chmod(webdir, 0o755)
        cert, key = webdir / 'placeholder.crt', webdir / 'placeholder.key'
        if not cert.exists() or not key.exists():
            fail('缺少占位证书')
        journal.save(own)
        atomic(own, caddy_own_file(port, camouflage, redirect, deny, cert, key), 0o644)
        journal.installed(str(own))
        for name, data in files.items():
            path = journal.save(name)
            atomic(path, data, 0o644)
            journal.installed(path)
        write_json(Path(journal_dir) / 'edits.json', {
            'headers': header_edits, 'main': str(main), 'webdir': str(webdir), 'port': port,
            'camouflage': camouflage, 'redirect': redirect, 'deny': list(deny)})
        caddy_validate(binary, main)
    except Exception:
        journal.restore()
        raise
    return {'files': sorted(files), 'direct': sorted(direct), 'deny': sorted(deny)}


def caddy_validate(binary, main):
    result = subprocess.run([binary, 'validate', '--config', str(main), '--adapter', 'caddyfile'],
                            text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if result.returncode:
        lines = [l for l in result.stderr.splitlines() if 'error' in l.lower()]
        fail('Caddy 配置检查失败：' + (lines[-1][:300] if lines else '见 caddy validate'))


def caddy_own(journal_dir, deny, binary):
    """Rewrite only the managed file with a new placeholder list."""
    path = Path(journal_dir) / 'edits.json'
    record = read_json(path)
    if not record:
        fail('找不到接入记录：' + str(journal_dir))
    webdir = Path(record['webdir'])
    own = webdir / 'sites.caddy'
    before = own.read_bytes()
    atomic(own, caddy_own_file(record['port'], record['camouflage'], record['redirect'], deny,
                               webdir / 'placeholder.crt', webdir / 'placeholder.key'), 0o644)
    try:
        caddy_validate(binary, record['main'])
    except ValueError:
        atomic(own, before, 0o644)
        raise
    record['deny'] = deny
    write_json(path, record)
    return {'deny': deny}


# --------------------------------------------------------------------------
# Nginx plan


def nginx_validate(binary, main):
    result = subprocess.run([binary, '-t', '-q', '-c', str(main)], text=True,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if result.returncode:
        lines = [l for l in result.stderr.splitlines() if 'emerg' in l or 'error' in l]
        fail('Nginx 配置检查失败：' + (lines[-1][:300] if lines else '见 nginx -t'))


def nginx_listen(port, proxy, default=False):
    return f'listen 127.0.0.1:{port} ssl' + (' default_server' if default else '') + (' proxy_protocol' if proxy else '') + ';'


def nginx_realip_lines(indent):
    return [f'{indent}set_real_ip_from 127.0.0.1;', f'{indent}real_ip_header proxy_protocol;']


def nginx_own_file(port, proxy, realip, camouflage, redirect, cert, key):
    lines = [f'# Managed by {TAG} (reality attach). Reached only through the REALITY node.',
             '# Names without their own server here never complete a TLS handshake.',
             'server {', '	' + nginx_listen(port, proxy, True), '	ssl_protocols TLSv1.2 TLSv1.3;',
             '	ssl_reject_handshake on;', '}', '']
    if camouflage:
        body = f'	return 308 {redirect}$request_uri;' if redirect else '	return 404;'
        lines += ['server {', '	' + nginx_listen(port, proxy), f'	server_name {camouflage};',
                  f'	ssl_certificate {cert};', f'	ssl_certificate_key {key};']
        if proxy and realip:
            lines += nginx_realip_lines('	')
        lines += ['	location / {', '	' + body, '	}', '}', '']
    return '\n'.join(lines)


def line_after(text, index):
    """Offset just past the newline that ends the line containing index."""
    end = text.find('\n', index)
    return -1 if end < 0 else end + 1


def nginx_apply(main, port, webdir, journal_dir, camouflage, redirect, direct, binary, proxy, realip, cert, key):
    main = Path(main).resolve()
    webdir = Path(webdir)
    journal = Journal(journal_dir)
    try:
        if BEGIN in main.read_text():
            fail('Nginx 配置里已经有本功能的配置，请先解除')
        sites, http = nginx_sites(main)
        http = [h for h in http if h['file'] == str(main)]
        if len(http) != 1:
            fail('需要 nginx.conf 里正好有一个 http 块')
        own = webdir / 'sites.conf'
        changes = {}
        text = main.read_text()
        close = http[0]['node']['close']
        at = text.rfind('\n', 0, close) + 1
        changes.setdefault(str(main), []).append((at, at, f'\t{BEGIN}\n\tinclude {own};\n\t{END}\n'))
        for site in sites:
            names = [n for n in site['names'] if n in direct]
            if not names:
                continue
            source = Path(site['file']).read_text()
            at = line_after(source, site['open'] - 1)
            if at < 0 or at > site['close']:
                fail('无法在单行 server 块里添加回落入口：' + site['file'])
            body = ['\t' + BEGIN, '\t' + nginx_listen(port, proxy)]
            if proxy and realip and not site['realip']:
                body += nginx_realip_lines('\t')
            body.append('\t' + END)
            changes.setdefault(site['file'], []).append((at, at, '\n'.join(body) + '\n'))
        files = {}
        for name, items in changes.items():
            files[name] = edits(Path(name).read_text(), items)
        webdir.mkdir(parents=True, exist_ok=True)
        os.chmod(webdir, 0o755)
        journal.save(own)
        atomic(own, nginx_own_file(port, proxy, realip, camouflage, redirect, cert, key), 0o644)
        journal.installed(str(own))
        for name, data in files.items():
            path = journal.save(name)
            atomic(path, data, 0o644)
            journal.installed(path)
        write_json(Path(journal_dir) / 'edits.json', {
            'server': 'nginx', 'files': sorted(files), 'main': str(main), 'webdir': str(webdir), 'port': port,
            'camouflage': camouflage, 'redirect': redirect, 'deny': []})
        nginx_validate(binary, main)
    except Exception:
        journal.restore()
        raise
    return {'files': sorted(files), 'direct': sorted(direct)}


def nginx_detach(journal_dir, binary):
    record = read_json(Path(journal_dir) / 'edits.json')
    if not record:
        fail('找不到接入记录：' + str(journal_dir))
    texts = {name: remove_marked(Path(name).read_text(), trim=False) for name in record['files']}
    for name, data in texts.items():
        atomic(name, data, 0o644)
    webdir = Path(record['webdir'])
    (webdir / 'sites.conf').unlink(missing_ok=True)
    try:
        webdir.rmdir()
    except OSError:
        pass
    nginx_validate(binary, record['main'])
    return {'files': sorted(texts)}


def remove_marked(text, trim=True):
    out, skipping = [], False
    for line in text.splitlines(keepends=True):
        stripped = line.strip()
        if stripped == BEGIN:
            skipping = True
            continue
        if stripped == END:
            skipping = False
            continue
        if not skipping:
            out.append(line)
    if skipping:
        fail('标记不完整，请手动检查配置')
    result = ''.join(out)
    # Drop the blank line left in front of the removed import.
    while trim and result.endswith('\n\n'):
        result = result[:-1]
    return result


def caddy_detach(journal_dir, binary):
    record = read_json(Path(journal_dir) / 'edits.json')
    if not record:
        fail('找不到接入记录：' + str(journal_dir))
    problems = []
    texts = {}
    for item in record['headers']:
        text = texts.get(item['file']) or Path(item['file']).read_text()
        if text.count(item['after']) != 1:
            problems.append(item['file'])
            continue
        texts[item['file']] = text.replace(item['after'], item['before'])
    main = record['main']
    texts[main] = remove_marked(texts.get(main) or Path(main).read_text())
    if problems:
        fail('这些文件的站点地址行被改过，请手动去掉 :端口 地址后再解除：' + '、'.join(problems))
    for name, data in texts.items():
        atomic(name, data, 0o644)
    webdir = Path(record['webdir'])
    for child in ('sites.caddy', 'placeholder.crt', 'placeholder.key'):
        (webdir / child).unlink(missing_ok=True)
    try:
        webdir.rmdir()
    except OSError:
        pass
    result = subprocess.run([binary, 'validate', '--config', main, '--adapter', 'caddyfile'],
                            text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if result.returncode:
        fail('解除后 Caddy 配置检查失败，请检查 ' + main)
    return {'files': sorted(texts)}


def main():
    args = sys.argv[1:]
    try:
        if args[:1] == ['scan'] and len(args) >= 5:
            out = scan(args[1], args[2], args[3], args[4:])
        elif args[:1] == ['apply'] and len(args) == 11 and args[1] == 'caddy':
            _, _, main_file, port, webdir, journal, camouflage, redirect, direct, deny, binary = args
            out = caddy_apply(main_file, int(port), webdir, journal, camouflage, redirect,
                              set(json.loads(direct)), sorted(set(json.loads(deny))), binary)
        elif args[:1] == ['apply'] and len(args) == 14 and args[1] == 'nginx':
            (_, _, main_file, port, webdir, journal, camouflage, redirect, direct, binary,
             proxy, realip, cert, key) = args
            out = nginx_apply(main_file, int(port), webdir, journal, camouflage, redirect,
                              set(json.loads(direct)), binary, proxy == '1', realip == '1', cert, key)
        elif args[:1] == ['detach'] and len(args) == 4 and args[1] == 'nginx':
            out = nginx_detach(args[2], args[3])
        elif args[:1] == ['own'] and len(args) == 4:
            out = caddy_own(args[1], sorted(set(json.loads(args[2]))), args[3])
        elif args[:1] == ['rollback'] and len(args) == 2:
            Journal(args[1]).restore()
            out = {'restored': True}
        elif args[:1] == ['detach'] and len(args) == 4 and args[1] == 'caddy':
            out = caddy_detach(args[2], args[3])
        else:
            fail('用法：reality_attach.py scan|apply|own|rollback|detach …')
    except (ValueError, OSError) as error:
        print(str(error), file=sys.stderr)
        return 1
    print(json.dumps(out, ensure_ascii=False))
    return 0


if __name__ == '__main__':
    sys.exit(main())
