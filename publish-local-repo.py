#!/usr/bin/env python3
"""将已构建的 deb 增量发布至本地 Sileo 源；不重建或删除旧版本。"""
import argparse
import bz2
import fcntl
import gzip
import hashlib
import lzma
import os
from pathlib import Path
import subprocess
import tempfile
from urllib.request import build_opener, ProxyHandler

ROOT = Path(__file__).resolve().parent
REPO = ROOT / 'repo'
LIVE = Path('/tmp/jgpt-repo')


def digest(data):
    return hashlib.sha256(data).hexdigest()


def atomic(path, data):
    with tempfile.NamedTemporaryFile(dir=path.parent, prefix=f'.{path.name}.', delete=False) as out:
        name = Path(out.name)
        out.write(data)
    try:
        name.chmod(0o644)
        os.replace(name, path)
    finally:
        name.unlink(missing_ok=True)


def parse(text):
    return [dict(line.split(': ', 1) for line in block.splitlines() if ': ' in line) for block in text.strip().split('\n\n') if block.strip()]


def verify_package(path, row):
    data = path.read_bytes()
    if len(data) != int(row['Size']) or digest(data) != row['SHA256']:
        raise SystemExit(f'历史安装包校验失败：{path}')
    return data


def publish(package):
    control = subprocess.check_output(['ar', 'p', str(package), 'control.tar.gz'])
    metadata = subprocess.check_output(['tar', '-xOzf', '-', './control'], input=control).decode().strip()
    info = parse(metadata)[0]
    if info['Package'] != 'com.wechatai.analysis' or info['Architecture'] != 'iphoneos-arm64' or package.name != f"{info['Package']}_{info['Version']}_{info['Architecture']}.deb":
        raise SystemExit('安装包标识、架构或版本文件名不匹配')
    old = (REPO / 'Packages').read_text()
    if (LIVE / 'Packages').exists() and (LIVE / 'Packages').read_text() != old:
        raise SystemExit('磁盘源和 HTTP 服务索引不一致，请先核对，避免覆盖历史')
    rows = parse(old)
    data = package.read_bytes()
    relative = 'debs/' + package.name
    existing = [r for r in rows if r['Version'] == info['Version'] and r['Package'] == info['Package']]
    if existing and (len(existing) != 1 or existing[0]['SHA256'] != digest(data)):
        raise SystemExit('同版本已有不同安装包，必须递增版本号')
    if not existing:
        row = dict(info, Filename=relative, Size=str(len(data)), MD5Sum=hashlib.md5(data).hexdigest(), SHA256=digest(data))
        new = metadata + f'\nFilename: {relative}\nSize: {len(data)}\nMD5Sum: {row["MD5Sum"]}\nSHA256: {row["SHA256"]}\n\n'
        index = (old.rstrip() + '\n\n' + new).encode()
    else:
        index = old.encode()
    payloads = {'Packages':index, 'Packages.gz':gzip.compress(index, mtime=0), 'Packages.xz':lzma.compress(index), 'Packages.lzma':lzma.compress(index, format=lzma.FORMAT_ALONE), 'Packages.bz2':bz2.compress(index)}
    release = (REPO / 'Release').read_text().split('MD5Sum:', 1)[0]
    release += 'MD5Sum:\n' + ''.join(f' {hashlib.md5(v).hexdigest()}  {len(v)} {k}\n' for k,v in payloads.items())
    release += 'SHA256:\n' + ''.join(f' {digest(v)}  {len(v)} {k}\n' for k,v in payloads.items())
    payloads['Release'] = release.encode()
    # 校验现有包，两个目录只补缺、不覆盖旧安装包；所有包就位后才更新索引。
    for row in rows:
        rel = Path(row['Filename'])
        if rel.parent != Path('debs'):
            raise SystemExit(f'异常历史下载路径：{rel}')
        candidates = [p for p in (REPO / rel, LIVE / rel) if p.exists()]
        if not candidates:
            raise SystemExit(f'缺少历史安装包：{rel}')
        for p in candidates:
            verify_package(p, row)
    for root in (REPO, LIVE):
        dest = root / relative
        if dest.exists() and digest(dest.read_bytes()) != digest(data):
            raise SystemExit(f'同名安装包内容不同：{dest}')
    for root in (REPO, LIVE):
        (root / 'debs').mkdir(parents=True, exist_ok=True)
        for row in rows:
            rel = row['Filename']
            dest = root / rel
            if not dest.exists():
                other = LIVE if root == REPO else REPO
                atomic(dest, verify_package(other / rel, row))
        dest = root / relative
        if not dest.exists():
            atomic(dest, data)
        for name, content in payloads.items():
            atomic(root / name, content)
    opener = build_opener(ProxyHandler({}))
    for name, content in payloads.items():
        with opener.open('http://127.0.0.1:8899/' + name, timeout=5) as response:
            assert response.read() == content, f'HTTP 索引内容不一致：{name}'
    with opener.open('http://127.0.0.1:8899/' + relative, timeout=10) as response:
        assert digest(response.read()) == digest(data), 'HTTP 安装包内容不一致'
    print(f'发布 {info["Version"]} 成功；保留 {len(rows) - len(existing)} 个旧版本，索引共 {len(parse(index.decode()))} 条；SHA256: {digest(data)}')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('package', type=Path)
    args = parser.parse_args()
    with open('/tmp/jgpt-repo-publish.lock', 'a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        publish(args.package.resolve())
