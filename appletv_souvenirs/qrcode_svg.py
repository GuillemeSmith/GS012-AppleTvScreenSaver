"""Pure-Python ISO/IEC 18004 QR Code SVG generator (Byte mode, ECC Level L, Versions 1-5)."""

from __future__ import annotations

import html

# Version specifications for ECC Level L (Byte mode):
# version -> (size, total_data_codewords, ec_codewords, alignment_positions)
_VERSION_SPECS: dict[int, tuple[int, int, int, list[int]]] = {
    1: (21, 19, 7, []),
    2: (25, 34, 10, [6, 18]),
    3: (29, 55, 15, [6, 22]),
    4: (33, 80, 20, [6, 26]),
    5: (37, 108, 26, [6, 30]),
}

# GF(256) with primitive polynomial x^8 + x^4 + x^3 + x^2 + 1 (0x11D)
_GF_EXP = [0] * 512
_GF_LOG = [0] * 256
_x = 1
for _i in range(255):
    _GF_EXP[_i] = _x
    _GF_LOG[_x] = _i
    _x <<= 1
    if _x & 0x100:
        _x ^= 0x11D
for _i in range(255, 512):
    _GF_EXP[_i] = _GF_EXP[_i - 255]


def _gf_mul(a: int, b: int) -> int:
    if a == 0 or b == 0:
        return 0
    return _GF_EXP[_GF_LOG[a] + _GF_LOG[b]]


def _rs_generator(degree: int) -> list[int]:
    poly = [1]
    for i in range(degree):
        # Multiply poly by (x - alpha^i) == (x + alpha^i) in GF(2^8)
        factor = [1, _GF_EXP[i]]
        res = [0] * (len(poly) + 1)
        for j, p in enumerate(poly):
            for k, f in enumerate(factor):
                res[j + k] ^= _gf_mul(p, f)
        poly = res
    return poly


def _rs_remainder(data: list[int], ec_count: int) -> list[int]:
    gen = _rs_generator(ec_count)
    buf = list(data) + [0] * ec_count
    for i in range(len(data)):
        coef = buf[i]
        if coef != 0:
            for j in range(1, len(gen)):
                buf[i + j] ^= _gf_mul(gen[j], coef)
    return buf[len(data) :]


def _compute_format_bits(mask_pattern: int = 0) -> int:
    """Compute 15-bit format info for ECC Level L (01) and given mask pattern."""
    # Level L = 0b01
    data = (0b01 << 3) | (mask_pattern & 0b111)
    rem = data << 10
    gen = 0x537
    for bit in range(14, 9, -1):
        if rem & (1 << bit):
            rem ^= gen << (bit - 10)
    raw = (data << 10) | rem
    return raw ^ 0x5412


def _choose_version(byte_len: int) -> int:
    # Byte mode overhead: 4 bits mode + 8 bits length (for versions 1-9) + 4 bits terminator max
    for ver, (_, data_cw, _, _) in _VERSION_SPECS.items():
        # Capacity in bytes: floor((data_cw * 8 - 12) / 8) = data_cw - 2 (Wait: 4+8 = 12 bits = 1.5 bytes,
        # plus 4 bits terminator fits in remaining 4 bits if data_cw*8 - (12 + 8*n) >= 4 -> 8*n <= data_cw*8 - 16 -> n <= data_cw - 2,
        # actually terminator is optional if full, so 12 + 8*n <= data_cw*8 -> n <= data_cw - 2 when 12 bits used, Wait:
        # 4 + 8 = 12 bits. If n = data_cw - 2, bits = 12 + 8*(data_cw-2) = 8*data_cw - 4, plus 4-bit terminator = 8*data_cw!)
        max_bytes = data_cw - 2
        if byte_len <= max_bytes:
            return ver
    raise ValueError(f"QR payload too long ({byte_len} bytes; max 106 bytes for Version 5 Level L)")


def _encode_data(payload: bytes, version: int) -> list[int]:
    _, data_cw, ec_cw, _ = _VERSION_SPECS[version]
    bits: list[int] = []

    def push_bits(val: int, count: int) -> None:
        for shift in range(count - 1, -1, -1):
            bits.append((val >> shift) & 1)

    # Mode indicator: Byte = 0100
    push_bits(0b0100, 4)
    # Character count indicator (8 bits for versions 1-9)
    push_bits(len(payload), 8)
    for b in payload:
        push_bits(b, 8)

    total_bits = data_cw * 8
    terminator = min(4, total_bits - len(bits))
    push_bits(0, terminator)
    while len(bits) % 8 != 0:
        bits.append(0)

    codewords: list[int] = []
    for i in range(0, len(bits), 8):
        byte = 0
        for b in bits[i : i + 8]:
            byte = (byte << 1) | b
        codewords.append(byte)

    pad_bytes = (0xEC, 0x11)
    pad_idx = 0
    while len(codewords) < data_cw:
        codewords.append(pad_bytes[pad_idx])
        pad_idx ^= 1

    ec_bytes = _rs_remainder(codewords, ec_cw)
    return codewords + ec_bytes


def _build_matrix(text: str) -> list[list[bool]]:
    payload = text.encode("utf-8")
    version = _choose_version(len(payload))
    size, _, _, align_pos = _VERSION_SPECS[version]
    all_codewords = _encode_data(payload, version)

    matrix: list[list[bool | None]] = [[None] * size for _ in range(size)]
    is_function: list[list[bool]] = [[False] * size for _ in range(size)]

    def set_func(r: int, c: int, dark: bool) -> None:
        matrix[r][c] = dark
        is_function[r][c] = True

    def place_finder(top: int, left: int) -> None:
        for dr in range(-1, 8):
            for dc in range(-1, 8):
                r, c = top + dr, left + dc
                if 0 <= r < size and 0 <= c < size:
                    if 0 <= dr <= 6 and 0 <= dc <= 6:
                        dark = (
                            dr in (0, 6)
                            or dc in (0, 6)
                            or (2 <= dr <= 4 and 2 <= dc <= 4)
                        )
                    else:
                        dark = False
                    set_func(r, c, dark)

    place_finder(0, 0)
    place_finder(0, size - 7)
    place_finder(size - 7, 0)

    # Timing patterns
    for i in range(8, size - 8):
        dark = i % 2 == 0
        set_func(6, i, dark)
        set_func(i, 6, dark)

    # Alignment patterns
    for r_center in align_pos:
        for c_center in align_pos:
            if is_function[r_center][c_center]:
                continue
            for dr in range(-2, 3):
                for dc in range(-2, 3):
                    dark = max(abs(dr), abs(dc)) != 1
                    set_func(r_center + dr, c_center + dc, dark)

    # Dark module
    set_func(4 * version + 9, 8, True)

    # Reserve format info areas (filled after placing data/masking)
    for i in range(9):
        if not is_function[8][i]:
            set_func(8, i, False)
        if not is_function[i][8]:
            set_func(i, 8, False)
    for i in range(8):
        set_func(8, size - 1 - i, False)
        if i < 7:
            set_func(size - 1 - i, 8, False)

    # Place data + EC bits in zig-zag order
    bit_stream: list[int] = []
    for cw in all_codewords:
        for shift in range(7, -1, -1):
            bit_stream.append((cw >> shift) & 1)

    bit_idx = 0
    col = size - 1
    upward = True
    while col > 0:
        if col == 6:
            col -= 1
        rows = range(size - 1, -1, -1) if upward else range(size)
        for r in rows:
            for c in (col, col - 1):
                if not is_function[r][c]:
                    bit = bit_stream[bit_idx] if bit_idx < len(bit_stream) else 0
                    bit_idx += 1
                    # Apply Mask 0: (r + c) % 2 == 0
                    if (r + c) % 2 == 0:
                        bit ^= 1
                    matrix[r][c] = bool(bit)
        upward = not upward
        col -= 2

    # Write 15-bit format information (Mask 0, ECC Level L => 0x77C4)
    fmt = _compute_format_bits(0)
    # Bit 14 (MSB) down to Bit 0 (LSB)
    # Top-left horizontal + vertical around finder
    horiz_tl = [0, 1, 2, 3, 4, 5, 7, 8]
    for idx, c in enumerate(horiz_tl):
        bit = bool((fmt >> (14 - idx)) & 1)
        matrix[8][c] = bit
    vert_tl = [7, 5, 4, 3, 2, 1, 0]
    for idx, r in enumerate(vert_tl):
        bit = bool((fmt >> (6 - idx)) & 1)
        matrix[r][8] = bit

    # Bottom-left vertical (bits 14..8) and top-right horizontal (bits 7..0)
    for idx in range(7):
        bit = bool((fmt >> (14 - idx)) & 1)
        matrix[size - 1 - idx][8] = bit
    for idx in range(8):
        bit = bool((fmt >> (7 - idx)) & 1)
        matrix[8][size - 8 + idx] = bit

    return [[bool(cell) for cell in row] for row in matrix]


def generate_qr_svg(text: str, box_size: int = 8, quiet_zone: int = 4) -> str:
    """Render text as a standalone, crisp SVG QR code."""
    matrix = _build_matrix(text)
    n = len(matrix)
    total = n + quiet_zone * 2
    px = total * box_size

    paths: list[str] = []
    for r, row in enumerate(matrix):
        c = 0
        while c < n:
            if row[c]:
                start = c
                while c < n and row[c]:
                    c += 1
                width = c - start
                x = start + quiet_zone
                y = r + quiet_zone
                paths.append(f"M{x},{y}h{width}v1h-{width}z")
            else:
                c += 1

    path_d = "".join(paths)
    escaped_title = html.escape(text, quote=True)
    return (
        f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {total} {total}" '
        f'width="{px}" height="{px}" role="img" aria-label="QR Code {escaped_title}" '
        f'shape-rendering="crispEdges">'
        f'<rect width="{total}" height="{total}" fill="#ffffff"/>'
        f'<path d="{path_d}" fill="#0f172a"/>'
        f"</svg>"
    )


def _self_test() -> None:
    fmt = _compute_format_bits(0)
    assert fmt == 0x77C4, f"Expected format bits 0x77C4, got {hex(fmt)}"
    m1 = _build_matrix("http://192.168.1.10:8090")
    assert len(m1) == 25  # 24 bytes -> Version 2 (25x25)
    svg = generate_qr_svg("http://192.168.1.10:8090")
    assert svg.startswith("<svg") and "</svg>" in svg


if __name__ == "__main__":
    _self_test()
    print("qrcode_svg self-test OK")
