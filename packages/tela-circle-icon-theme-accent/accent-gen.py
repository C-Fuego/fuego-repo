#!/usr/bin/env python3
"""
从已安装的 Tela circle 主题生成"跟随 accent 色"的覆盖主题。

* 16/22/24px：文件夹图标原样复制（保持原本的黑白/文字色样貌，同时保证
  KDE 在这些尺寸下用专用图标，而不是把 scalable 大图缩小顶替）。
* scalable（32px 以上）：把元素的 ColorScheme-Highlight 换成 ColorScheme-Accent，
  使其跟随系统 accent 色；具名固定色变体（folder-blue 等，无类名的）保持原色。
* 覆盖主题只含 places 目录，其余图标靠 Inherits 回落到原主题。

用法：accent-gen.py --dest <输出根目录> <基础主题目录>...
"""

import argparse
import os
import re
import shutil
import sys

SIZES = ("16", "22", "24", "scalable")
PATCH_SIZES = {"scalable"}

STYLE_RE = re.compile(r'<style[^>]*id="current-color-scheme"[^>]*>')
HIGHLIGHT_RE = re.compile(r"\.ColorScheme-Highlight\s*\{\s*color:\s*(#[0-9a-fA-F]{3,8})")
DEFAULT_FALLBACK = "#5294e2"


def patch_svg(text):
    """把彩色大图标的主体颜色接到 accent 上。"""
    m = HIGHLIGHT_RE.search(text)
    fallback = m.group(1) if m else DEFAULT_FALLBACK

    has_highlight = 'class="ColorScheme-Highlight"' in text
    text = text.replace('class="ColorScheme-Highlight"', 'class="ColorScheme-Accent"')
    if not has_highlight:  # 没有 Highlight 用法的文件（保险）
        text = text.replace('class="ColorScheme-Text"', 'class="ColorScheme-Accent"')

    if ".ColorScheme-Accent" not in text:  # 给不注入样式的程序兜底
        rule = "\n.ColorScheme-Accent { color:%s; }" % fallback
        m = STYLE_RE.search(text)
        if m:
            text = text[: m.end()] + rule + text[m.end():]
        else:
            text = re.sub(
                r"(<svg[^>]*>)",
                r'\1<style id="current-color-scheme" type="text/css">'
                + rule.strip()
                + "</style>",
                text,
                count=1,
            )
    return text


def read_index(base_dir):
    path = os.path.join(base_dir, "index.theme")
    name, comment = os.path.basename(base_dir), ""
    for line in open(path, encoding="utf-8"):
        if line.startswith("Name="):
            name = line.split("=", 1)[1].strip()
        elif line.startswith("Comment="):
            comment = line.split("=", 1)[1].strip()
    return name, comment


def build_index(base_dir, theme, display, comment):
    """复制基础主题里我们需要的目录块，并改写元数据。"""
    text = open(os.path.join(base_dir, "index.theme"), encoding="utf-8").read()

    pre, groups, cur = [], [], None
    for line in text.splitlines(True):
        if line.startswith("["):
            cur = [line.strip()[1:-1], []]
            groups.append(cur)
        elif cur is None:
            pre.append(line)
        else:
            cur[1].append(line)

    wanted = set()
    for size in SIZES:
        wanted.add(size + "/places")
        wanted.add(size + "@2x/places")

    kept = [
        (name, lines)
        for name, lines in groups
        if name == "Icon Theme" or (name in wanted and os.path.isdir(os.path.join(base_dir, name)))
    ]

    dirs = [n for n, _ in kept if n.endswith("/places") and "@" not in n]
    scaled = [n for n, _ in kept if n.endswith("/places") and "@" in n]

    out = []
    for name, lines in kept:
        out.append("[%s]\n" % name)
        for line in lines:
            if name == "Icon Theme":
                if line.startswith("Name="):
                    line = "Name=%s\n" % display
                elif line.startswith("Comment="):
                    line = "Comment=%s (accent-colored folders)\n" % comment
                elif line.startswith("Inherits="):
                    line = "Inherits=%s,hicolor\n" % theme
                elif line.startswith("Directories="):
                    line = "Directories=%s\n" % ",".join(dirs)
                elif line.startswith("ScaledDirectories="):
                    line = "ScaledDirectories=%s\n" % ",".join(scaled)
            out.append(line)
    return "".join(out)


def build_theme(base_dir, dest_root):
    theme = os.path.basename(base_dir.rstrip("/"))
    if theme.endswith("-Accent"):
        return 0
    if not os.path.isdir(os.path.join(base_dir, "scalable", "places")):
        return 0

    outdir = os.path.join(dest_root, theme + "-Accent")
    if os.path.isdir(outdir):
        shutil.rmtree(outdir)
    os.makedirs(outdir)

    name, comment = read_index(base_dir)
    with open(os.path.join(outdir, "index.theme"), "w", encoding="utf-8") as fh:
        fh.write(build_index(base_dir, theme, name + " Accent", comment))

    count = 0
    for size in SIZES:
        places = os.path.realpath(os.path.join(base_dir, size, "places"))
        if not os.path.isdir(places):
            continue
        dst = os.path.join(outdir, size, "places")
        os.makedirs(dst)
        for fname in sorted(os.listdir(places)):
            if not (fname.startswith("folder") and fname.endswith(".svg")):
                continue
            with open(os.path.join(places, fname), encoding="utf-8") as fh:
                svg = fh.read()
            if size in PATCH_SIZES:
                svg = patch_svg(svg)
            with open(os.path.join(dst, fname), "w", encoding="utf-8") as fh:
                fh.write(svg)
            count += 1

        if os.path.isdir(os.path.join(base_dir, size + "@2x")):
            os.symlink(size, os.path.join(outdir, size + "@2x"))

    return count


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--dest", required=True, help="输出根目录（如 $pkgdir/usr/share/icons）")
    ap.add_argument("themes", nargs="+", help="基础主题目录（如 /usr/share/icons/Tela-circle）")
    args = ap.parse_args()

    os.makedirs(args.dest, exist_ok=True)
    total, built = 0, []
    for base_dir in args.themes:
        n = build_theme(base_dir, args.dest)
        if n:
            built.append((os.path.basename(base_dir) + "-Accent", n))
            total += n

    if not built:
        sys.exit("error: 没有找到可用的 Tela circle 基础主题（需要已安装的 scalable/places 目录）")

    for name, n in built:
        print("  %-32s %4d 个 folder 图标" % (name, n))
    print("合计 %d 个文件" % total)


if __name__ == "__main__":
    main()
