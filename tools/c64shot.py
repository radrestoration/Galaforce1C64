"""Screenshots from the headless run, not from an emulator: the multicolour bitmap, screen matrix and colour RAM from
memory at the end of a frame, the border, background and sprites line by line from the VIC register writes
test_game_sprites.py logs (the same per-line sprite model its alien check uses: a sprite starts when its Y register
matches the line, checked late in the line, and shows its 21 rows from the next line on). The picture is VICE's PAL
view, 384x272 from raster line 16, the display window at (32, 35).

Only what this game uses is modelled: multicolour bitmap mode, 40 columns, no scrolling; multicolour sprites, not
expanded. Used by test_game_sprites.py's SHOTS=frame:file.png,..."""
import collections
from PIL import Image

# VICE's palette as the screenshots in screenshots/ were taken with it (sampled from them); the colours they do not
# show are Pepto's PAL values.
PAL = [(0, 0, 0), (255, 255, 255), (175, 60, 88), (126, 243, 214), (170, 64, 245), (98, 213, 50), (44, 61, 236),
       (255, 255, 70), (111, 79, 37), (67, 57, 0), (154, 103, 89), (68, 68, 68), (108, 108, 108), (154, 210, 132),
       (108, 94, 181), (149, 149, 149)]
W, H, TOP, LEFT = 384, 272, 16, 32


def render(mem, events, first_line, lines, cpl, path):
    """mem: 64K at the end of the frame; events: (cycle, addr, value) VIC writes from the start of the run;
    first_line: the frame's first raster line counted from the start of the run."""
    bank = (3 - (mem[0xDD00] & 3)) * 0x4000
    matrix = bank + (mem[0xD018] >> 4) * 0x400
    bitmap = bank + ((mem[0xD018] >> 3) & 1) * 0x2000
    assert mem[0xD011] & 0x20 and mem[0xD016] & 0x10, "not multicolour bitmap mode"
    assert matrix + 0x3F8 == 0x43F8, "sprite pointers are logged at $43F8"
    reg = collections.defaultdict(int)
    ev = 0
    img = Image.new("RGB", (W, H))
    px = img.load()
    active = [0] * 8
    row = [0] * 8
    for L in range(first_line - 1, first_line + TOP + H):
        tchk = L * cpl + cpl * 55 // 65
        while ev < len(events) and events[ev][0] <= tchk:
            reg[events[ev][1]] = events[ev][2]
            ev += 1
        lf = L - first_line
        y = lf - TOP
        if 0 <= y < H:
            line = [PAL[reg[0xD020] & 15]] * W
            dy = lf - 51
            if 0 <= dy < 200:
                bg = PAL[reg[0xD021] & 15]
                fg = [False] * W
                r, sub = divmod(dy, 8)
                for c in range(40):
                    b = mem[bitmap + r * 320 + c * 8 + sub]
                    m = mem[matrix + r * 40 + c]
                    cols = (bg, PAL[m >> 4], PAL[m & 15], PAL[mem[0xD800 + r * 40 + c] & 15])
                    for p in range(4):
                        v = (b >> (6 - 2 * p)) & 3
                        x = LEFT + c * 8 + p * 2
                        line[x] = line[x + 1] = cols[v]
                        fg[x] = fg[x + 1] = v >= 2
            for s in range(7, -1, -1):                       # sprite 0 on top: drawn last
                if not active[s]:
                    continue
                xs = reg[0xD000 + 2 * s] | (((reg[0xD010] >> s) & 1) << 8)
                d = bank + reg[0x43F8 + s] * 64 + row[s] * 3
                mc = (reg[0xD01C] >> s) & 1
                behind = (reg[0xD01B] >> s) & 1
                cols = (None, PAL[reg[0xD025] & 15], PAL[reg[0xD027 + s] & 15], PAL[reg[0xD026] & 15])
                bits = mem[d] << 16 | mem[d + 1] << 8 | mem[d + 2]
                for i in range(24):
                    if mc:
                        v = (bits >> (22 - (i & ~1))) & 3
                        col = cols[v]
                    else:
                        col = cols[2] if (bits >> (23 - i)) & 1 else None
                    x = xs + 8 + i
                    if col is None or not (LEFT <= x < LEFT + 320) or (behind and 0 <= dy < 200 and fg[x]):
                        continue
                    line[x] = col
            for x in range(W):
                px[x, y] = line[x]
        for s in range(8):                                   # (the next line's sprites: as the alien check models them)
            if active[s]:
                active[s] -= 1
                row[s] += 1
            elif (reg[0xD015] >> s) & 1 and reg[0xD001 + 2 * s] == (lf % lines) and lf < 256:
                active[s] = 21
                row[s] = 0
    img.save(path)
