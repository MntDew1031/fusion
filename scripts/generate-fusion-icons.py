#!/usr/bin/env python3
"""Regenerate Fusion's macOS and web icons from the checked-in SVG marks."""

from pathlib import Path
from tempfile import TemporaryDirectory
import hashlib
import shutil
import subprocess
import xml.etree.ElementTree as ET

from PIL import Image, ImageChops


ROOT = Path(__file__).resolve().parents[1]
RESOURCES = ROOT / "apps/macos/Sources/FusionMac/Resources"
MARK_HASHES = {
    "galaxy": "c8834d4e1e5359a5d66dee3732e3d1cec48cc03a4147566624a61543799b3f32",
    "drops": "864837286c1c07252af8495361fdea48be803926a141b75f9564a11aebe6c6fa",
}
TILE = '<rect x="100" y="100" width="824" height="824" rx="185" fill="{color}"/>'


def mark_svg(name: str) -> str:
    path = RESOURCES / f"{name}-mark.svg"
    raw = path.read_bytes()
    assert hashlib.sha256(raw).hexdigest() == MARK_HASHES[name], f"Source mark changed: {path}"
    svg = raw.decode("utf-8")
    assert svg.count("</defs>") == 1
    return svg


def render(svg: str, output: Path, scratch: Path) -> None:
    source = scratch / "render.svg"
    source.write_text(svg)
    output.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(["sips", "-s", "format", "png", str(source), "--out", str(output)],
                   check=True, stdout=subprocess.DEVNULL)


def main() -> None:
    galaxy = mark_svg("galaxy")
    drops = mark_svg("drops")
    composer_asset = ROOT / "apps/macos/Support/Fusion.icon/Assets/Galaxy.svg"
    composer_asset.parent.mkdir(parents=True, exist_ok=True)
    composer_asset.write_text(galaxy)
    native = {}
    with TemporaryDirectory() as directory:
        scratch = Path(directory)
        for name, source in (("Galaxy", galaxy), ("Drops", drops)):
            for appearance, color in (("Light", "#FFFFFF"), ("Dark", "#0B0B0D")):
                svg = source.replace("</defs>", "</defs>" + TILE.format(color=color))
                output = RESOURCES / f"Fusion{name}{appearance}.png"
                render(svg, output, scratch)
                native[(name, appearance)] = output

        # SVG favicons can follow the system appearance without JavaScript.
        themed = galaxy.replace(
            "</defs>",
            '</defs><style>.tile{fill:#FFFFFF}@media (prefers-color-scheme:dark){.tile{fill:#0B0B0D}}</style>'
            '<rect class="tile" x="100" y="100" width="824" height="824" rx="185"/>',
        )
        (ROOT / "src/app/icon.svg").write_text(themed)

        dark = Image.open(native[("Galaxy", "Dark")]).convert("RGBA")
        iconset = ROOT / "apps/macos/Support/AppIcon.iconset"
        iconset.mkdir(parents=True, exist_ok=True)
        for points in (16, 32, 128, 256, 512):
            for scale in (1, 2):
                filename = f"icon_{points}x{points}{'@2x' if scale == 2 else ''}.png"
                size = points * scale
                dark.resize((size, size), Image.Resampling.LANCZOS).save(iconset / filename)
        subprocess.run(["iconutil", "-c", "icns", str(iconset), "-o",
                        str(ROOT / "apps/macos/Support/Fusion.icns")], check=True)
        for size in (192, 512):
            dark.resize((size, size), Image.Resampling.LANCZOS).save(ROOT / f"public/icons/fusion-{size}.png")
        dark.resize((180, 180), Image.Resampling.LANCZOS).save(ROOT / "src/app/apple-icon.png")
        # The full-bleed background keeps a masked PWA icon opaque to its edge;
        # the original mark remains centered inside the platform safe zone.
        mask = Image.new("RGBA", (1024, 1024), "#0B0B0D")
        bare = scratch / "mark.png"
        render(galaxy, bare, scratch)
        mask.alpha_composite(Image.open(bare).convert("RGBA"))
        mask.resize((512, 512), Image.Resampling.LANCZOS).save(ROOT / "public/icons/fusion-maskable-512.png")
        dark.save(ROOT / "src/app/favicon.ico", format="ICO", sizes=[(16, 16), (32, 32), (48, 48)])

    for name, expected in (("Galaxy", galaxy), ("Drops", drops)):
        for appearance in ("Light", "Dark"):
            image = Image.open(native[(name, appearance)])
            assert image.size == (1024, 1024) and image.mode == "RGBA"
            assert image.getpixel((0, 0))[3] == 0
            color = (255, 255, 255) if appearance == "Light" else (11, 11, 13)
            assert image.getpixel((512, 150))[:3] == color
        assert ET.tostring(ET.fromstring(expected)) == ET.tostring(
            ET.fromstring((RESOURCES / f"{name.lower()}-mark.svg").read_text()))
    assert "prefers-color-scheme:dark" in (ROOT / "src/app/icon.svg").read_text()
    assert composer_asset.read_bytes() == (RESOURCES / "galaxy-mark.svg").read_bytes()
    maskable = Image.open(ROOT / "public/icons/fusion-maskable-512.png").convert("RGB")
    assert maskable.getpixel((0, 0)) == (11, 11, 13)
    mark_bounds = ImageChops.difference(maskable, Image.new("RGB", maskable.size, (11, 11, 13))).getbbox()
    assert mark_bounds and max((x - 256) ** 2 + (y - 256) ** 2
                               for x in (mark_bounds[0], mark_bounds[2])
                               for y in (mark_bounds[1], mark_bounds[3])) <= 204.8 ** 2, mark_bounds
    assert Image.open(iconset / "icon_512x512@2x.png").getpixel((512, 150))[:3] == (11, 11, 13)


if __name__ == "__main__":
    main()
