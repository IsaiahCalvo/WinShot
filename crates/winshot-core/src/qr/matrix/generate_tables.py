"""Generate documented QR ECI byte-to-Unicode tables using Python standard codecs."""

from pathlib import Path
from struct import pack

directory = Path(__file__).resolve().parent


def scalar(data, codec):
    try:
        return ord(data.decode(codec))
    except (UnicodeError, TypeError):
        return 0xFFFD


single = ["cp437"] + [f"iso8859_{n}" for n in range(2, 12)]
single += [f"iso8859_{n}" for n in (13, 14, 15, 16)]
single += [f"cp{n}" for n in (1250, 1251, 1252, 1256)]
(directory / "single.bin").write_bytes(
    b"".join(pack("<H", scalar(bytes([b]), codec)) for codec in single for b in range(256))
)

for name, codec, first, last, low, high in [
    ("sjis", "cp932", 0x81, 0xFC, 0x40, 0xFC),
    ("big5", "cp950", 0x81, 0xFE, 0x40, 0xFE),
    ("gb", "gb18030", 0x81, 0xFE, 0x40, 0xFE),
    ("kr", "euc_kr", 0xA1, 0xFE, 0xA1, 0xFE),
]:
    (directory / f"{name}.bin").write_bytes(
        b"".join(
            pack("<H", scalar(bytes([a, b]), codec))
            for a in range(first, last + 1)
            for b in range(low, high + 1)
        )
    )

ranges = []
for index in range(126 * 10 * 126 * 10):
    q, d = divmod(index, 10)
    q, c = divmod(q, 126)
    a, b = divmod(q, 10)
    value = scalar(bytes([a + 0x81, b + 0x30, c + 0x81, d + 0x30]), "gb18030")
    if value == 0xFFFD:
        continue
    if ranges and ranges[-1][1] + 1 == index and ranges[-1][2] + index - ranges[-1][0] == value:
        ranges[-1][1] = index
    else:
        ranges.append([index, index, value])
(directory / "gb-ranges.bin").write_bytes(b"".join(pack("<III", *r) for r in ranges))

