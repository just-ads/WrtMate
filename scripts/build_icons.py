"""Build the WrtMate Tabler outline subset from the ArkUI Icon enum."""

import argparse
import hashlib
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
from filecmp import cmp
from pathlib import Path


MAIN = Path(__file__).resolve().parents[1] / 'entry/src/main'
ENUM = MAIN / 'ets/components/AppIcon.ets'
FONTS = MAIN / 'resources/rawfile/fonts'
PACKAGE = '@tabler/icons-webfont@3.34.1'
SHA512 = (
    'b038af74162de254d8ee902ff8c575b7d6f32167b977404b05a97a76693f96a9'
    'e3b0c4950688ba1122ec49654a1aceffbb1e501f0cfefc08bd9b9ce767d730f2'
)


def icon_codes() -> list[str]:
    codes = set()
    names = set()
    with ENUM.open(encoding='utf-8') as source:
        lines = enumerate(source, 1)
        for _, line in lines:
            if line.strip() == 'export enum Icon {':
                break
        else:
            raise ValueError('未找到 export enum Icon')
        for number, line in lines:
            if line.strip() == '}':
                if not codes:
                    raise ValueError('Icon 枚举不能为空')
                return sorted(codes)
            match = re.fullmatch(r"([A-Z][A-Za-z0-9]*)\s*=\s*'\\u([0-9a-fA-F]{4})',?", line.strip())
            if not match:
                raise ValueError(f'{ENUM}:{number} 无法解析图标声明')
            name, code = match.groups()
            code = 'U+' + code.upper()
            if name in names or code in codes:
                raise ValueError(f'{ENUM}:{number} 图标名称或码点重复：{name} {code}')
            names.add(name)
            codes.add(code)
    raise ValueError('Icon 枚举缺少结束括号')


def build(work: Path, codes: list[str]) -> tuple[Path, Path]:
    archive = subprocess.check_output(
        ['npm', 'pack', '--ignore-scripts', '--silent', PACKAGE], cwd=work, text=True
    ).strip()
    package = work / archive
    digest = hashlib.sha512()
    with package.open('rb') as src:
        for chunk in iter(lambda: src.read(1024 * 1024), b''):
            digest.update(chunk)
    if digest.hexdigest() != SHA512:
        raise ValueError(f'{PACKAGE} 归档 SHA-512 不匹配，已停止生成')

    original = work / 'original.ttf'
    font = work / 'tabler-outline.ttf'
    license_file = work / 'tabler-LICENSE.txt'
    with tarfile.open(package, 'r:gz') as tar:
        for member, dest in [('package/dist/fonts/tabler-icons-outline.ttf', original),
                             ('package/LICENSE', license_file)]:
            with tar.extractfile(member) as src, dest.open('wb') as out:
                shutil.copyfileobj(src, out)

    subprocess.run([sys.executable, '-m', 'pip', 'install', '--disable-pip-version-check',
                    '--quiet', '--only-binary=:all:', '--target', str(work), 'fonttools==4.60.2'],
                   cwd=work, check=True)
    subprocess.run([sys.executable, '-m', 'fontTools.subset', str(original),
                    '--unicodes=' + ','.join(codes), '--no-ignore-missing-unicodes',
                    '--no-recalc-timestamp', '--output-file=' + str(font)], cwd=work, check=True)
    return font, license_file


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--check', action='store_true', help='只检查字体及许可证是否同步，不写入项目')
    args = parser.parse_args()
    codes = icon_codes()
    with tempfile.TemporaryDirectory(prefix='wrtmate-icons-') as tmp:
        outputs = build(Path(tmp), codes)
        changed = [p for p in outputs if not (FONTS / p.name).is_file()
                   or not cmp(p, FONTS / p.name, shallow=False)]
        if args.check and changed:
            raise SystemExit('图标资源未同步：' + ', '.join(p.name for p in changed))
        if changed:
            FONTS.mkdir(parents=True, exist_ok=True)
            for path in changed:
                shutil.copyfile(path, FONTS / path.name)
                print(f'已更新 {path.name}')
        print(f'图标字体与许可证已同步，共 {len(codes)} 个字形')


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, subprocess.CalledProcessError, tarfile.TarError) as error:
        raise SystemExit(str(error)) from error
