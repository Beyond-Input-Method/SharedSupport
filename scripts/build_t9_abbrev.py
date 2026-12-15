"""从公共 rime_ice 词典生成三端共享的九键简码库。"""
import argparse
import hashlib
import os
import re
import shutil
import subprocess
import tempfile
from pathlib import Path

LIMIT = 200_000
HAN = re.compile(r'[\u3400-\u9fff\U00020000-\U000323af]+')
PINYIN = re.compile(r'[a-z]+(?: [a-z]+)*')
SHARED = Path(__file__).resolve().parents[1]
SCHEMA = 'bim_t9_mixed.schema.yaml'
DICTIONARY = 'bim_t9_abbrev.dict.yaml'
OUTPUTS = (SCHEMA, 'bim_t9_mixed.prism.bin', 'bim_t9_abbrev.table.bin',
           'bim_t9_abbrev.reverse.bin')


def top_entries(lines, limit):
    entries = {}
    for line in lines:
        fields = line.rstrip('\r\n').split('\t')
        if len(fields) != 3:
            continue
        word, code, weight = fields
        if not HAN.fullmatch(word) or not PINYIN.fullmatch(code):
            continue
        key = word, ''.join(part[0] for part in code.split())
        score = int(float(weight))
        if key not in entries or score > entries[key][0]:
            entries[key] = score, code
    # 稳定排序，同权重沿用导出顺序，保留多音词的不同简码。
    if len(entries) < limit:
        raise ValueError(f'简码词条不足 {limit}，请重新编译 bim-pinyin 并检查导出表')
    for key in sorted(entries, key=lambda k: entries[k][0], reverse=True)[:limit]:
        weight, code = entries[key]
        # 用一个原子编码保留读音，prism 只索引首字母。Lua 以此恢复主词库音节。
        yield key[0], code.replace(' ', '_'), weight


def fingerprint(paths):
    digest = hashlib.sha256()
    for path in paths:
        digest.update(path.name.encode())
        digest.update(hashlib.sha256(path.read_bytes()).digest())
    return digest.hexdigest()


def publish(src, dest):
    # 同目录原子替换，避免客户端同时打包时读取半个词库。
    if dest.is_file() and src.read_bytes() == dest.read_bytes():
        return
    with tempfile.NamedTemporaryFile(dir=dest.parent, delete=False) as f:
        temp = Path(f.name)
    try:
        shutil.copy(src, temp)
        temp.replace(dest)
    finally:
        temp.unlink(missing_ok=True)


def sync_pinyin(output):
    # Rime 优先加载方案目录缓存，旧的 fuzz 棱镜不能与新词典混用。
    pinyin = SHARED.parent / 'space/schemas/bim-pinyin/build'
    if pinyin.is_dir():
        for name in OUTPUTS:
            publish(output / name, pinyin / name)


def build(ensure=False):
    tools = SHARED.parents[1] / 'tools/rime'
    deployer = tools / 'bin/rime_deployer'
    output = SHARED / 'build'
    output.mkdir(exist_ok=True)
    stamp = output / '.t9-abbrev.sha256'
    inputs = [Path(__file__), SHARED / SCHEMA, SHARED / 'rime_ice.schema.yaml',
              SHARED / 'rime_ice.dict.yaml', deployer, tools / 'lib/librime.1.dylib']
    inputs.extend(sorted((SHARED / 'cn_dicts').glob('*.dict.yaml')))
    artifacts = [SHARED / DICTIONARY] + [output / name for name in OUTPUTS]
    source_hash = fingerprint(inputs)
    if ensure and stamp.exists() and all(f.is_file() for f in artifacts):
        if stamp.read_text() == source_hash + fingerprint(artifacts):
            sync_pinyin(output)
            print('复用 SharedSupport 九键简码库')
            return

    with tempfile.TemporaryDirectory(prefix='bim-t9-') as tmp:
        stage = Path(tmp)
        compiled = stage / 'build'
        compiled.mkdir()

        def compile_schema(schema):
            subprocess.run([deployer, '--compile', schema, stage, SHARED, compiled],
                           cwd=stage, check=True,
                           env=dict(os.environ, DYLD_LIBRARY_PATH=str(tools / 'lib')))

        # 总是从公共词典生成新导出表，不依赖任一客户端的旧 build。
        compile_schema(SHARED / 'rime_ice.schema.yaml')
        table = compiled / 'rime_ice.table.txt'
        dictionary = stage / DICTIONARY
        with table.open(encoding='utf-8') as source, dictionary.open('w', encoding='utf-8') as out:
            out.write('---\nname: bim_t9_abbrev\nversion: "1.0"\nsort: by_weight\n'
                      'use_preset_vocabulary: false\n...\n')
            for row in top_entries(source, LIMIT):
                print(*row, sep='\t', file=out)
        shutil.copyfile(SHARED / SCHEMA, stage / SCHEMA)
        compile_schema(stage / SCHEMA)
        files = [dictionary] + [compiled / name for name in OUTPUTS]
        if any(not f.stat().st_size for f in files):
            raise RuntimeError('九键简码编译产物为空')
        if 'dictionary: bim_t9_abbrev' not in (compiled / SCHEMA).read_text():
            raise RuntimeError('编译后的补词方案未引用独立简码库')
        for src, dest in zip(files, artifacts):
            publish(src, dest)
        sync_pinyin(output)
        stamp.write_text(source_hash + fingerprint(artifacts))
        print(f'已生成 {LIMIT} 条九键简码和编译产物：{SHARED}')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--ensure', action='store_true', help='输入和产物均未变化时跳过编译')
    build(parser.parse_args().ensure)
