"""Consume the actual Swift sender's frames with the Python receiver. No Pillow needed."""
import json
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "server"))
from image_paste import ImageUpload, MAX_IMAGE_BYTES, CHUNK_BYTES

wire = bytearray(Path(sys.argv[1]).read_bytes())
assert MAX_IMAGE_BYTES == 20 * 1024 * 1024 and CHUNK_BYTES == 65536
upload = None
while wire:
    end = wire.index(b"\n")
    header = json.loads(wire[:end])
    del wire[:end + 1]
    assert header["cmd"] == "image_paste"
    if upload is None:
        upload = ImageUpload(header["id"], None)
    complete = upload.receive(header, None, wire)
    assert complete == (not wire)
assert upload and upload.data == bytes(range(256)) * 512 + bytes(range(17))
print("Python verified all 131089 bytes from Swift")
