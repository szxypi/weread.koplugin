"""Two distinctive synthetic grayscale covers; no private source or external image tool."""
import struct
import zlib

from synthetic_upload_epub import FILES, _archive


def cover_png(width, height, first, second):
    def chunk(name, value):
        return (struct.pack('>I', len(value)) + name + value
                + struct.pack('>I', zlib.crc32(name + value)))

    scanlines = b''.join(b'\x00' + bytes([first if y < height // 2 else second]) * width
                         for y in range(height))
    header = struct.pack('>IIBBBBB', width, height, 8, 0, 0, 0, 0)
    return b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', header) + chunk(b'IDAT', zlib.compress(scanlines)) + chunk(b'IEND', b'')


def with_cover(first=30, second=212):
    files = dict(FILES)
    files['EPUB/cover.png'] = cover_png(84, 128, first, second)
    files['EPUB/package.opf'] = files['EPUB/package.opf'].replace(
        b'</metadata>', b'<meta name="cover" content="cover-image"/></metadata>').replace(
        b'</manifest>', b'<item id="cover-image" href="cover.png" media-type="image/png" properties="cover-image"/></manifest>')
    return _archive(files)
