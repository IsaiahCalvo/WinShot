"""Regenerate independent QR and archive fixtures with qrcode and Pillow."""

from io import BytesIO
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZIP_STORED, ZipFile

import qrcode
from PIL import Image

directory = Path(__file__).parent / "fixtures"
directory.mkdir(exist_ok=True)

with (directory / "qr-symbols.bin").open("wb") as output:
    for version in range(1, 41):
        for level, correction in enumerate([
            qrcode.constants.ERROR_CORRECT_L,
            qrcode.constants.ERROR_CORRECT_M,
            qrcode.constants.ERROR_CORRECT_Q,
            qrcode.constants.ERROR_CORRECT_H,
        ]):
            qr = qrcode.QRCode(version=version, error_correction=correction, border=0, mask_pattern=version % 8)
            qr.add_data(f"W{version}L{level}", optimize=0)
            qr.make(fit=False)
            matrix = qr.get_matrix()
            bits = [value for line in matrix for value in line]
            output.write(bytes(
                sum(bit << index for index, bit in enumerate(bits[start : start + 8]))
                for start in range(0, len(bits), 8)
            ))

def png(mode, color):
    output = BytesIO()
    Image.new(mode, (8, 7), color).save(output, "PNG")
    return output.getvalue()

with ZipFile(directory / "v1-project.winshot", "w") as output:
    output.writestr("source.png", png("RGB", (4, 13, 23)), ZIP_STORED)
    output.writestr("annotations.json", """{
      "version": 1,
      "annotations": [
        {"type":"line","points":[[-2,1],[5,1]],"dash":"Dashed","z":1,"tx":0,"ty":0},
        {"type":"image","rect":[1,2,3,4],"image":0,"z":2,"tx":0,"ty":0},
        {"type":"redact","rect":[2,3,2,3],"style":"BlackOut","z":3,"tx":0,"ty":0}
      ],
      "futureField": {"retained":true}
    }""", ZIP_DEFLATED)
    output.writestr("images/0.png", png("RGBA", (90, 80, 70, 255)), ZIP_STORED)

