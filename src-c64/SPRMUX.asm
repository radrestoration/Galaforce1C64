;;
;; Galaforce 1 ( BBC Micro ) from the original 6502 source code, adapted to assemble using beebasm
;;
;; (c) Kevin Edwards 1986-2019
;;
;; Twitter @KevEdwardsRetro
;;
;; C64 port - hardware sprites for the aliens: a Y-sorted raster-IRQ multiplexer (8 sprites, any number of
;; aliens). Developed and checked headless in spritetest/sprtest.s + tools/test_sprtest.py (see there for
;; how the schedule was derived); this is the same engine reading the game's own alien arrays.
;;
;; The game keeps alien_x (colour pixels, 0-159) and alien_y (the BBC's own scanline, 0-255). spr_build,
;; called once a frame, turns every active alien into an object - hardware X = 24 + 2*alien_x, Y = 50 +
;; spr_ymap[alien_y] (the 256-line BBC screen scaled onto the 200-line one), shape = its type, or the
;; explosion frame while it is exploding - sorts them by Y and builds the next frame's list. The raster IRQ
;; at SPR_TOP_LINE swaps it in, programs the first 8 objects, and chains one IRQ per further object, each
;; just early enough to be done before the object's Y and not before the sprite it re-uses has finished
;; its 16 lines of data. An object that cannot be fitted in is moved down a few lines (never dropped, apart
;; from those that would overlap the score bar or the flags/lives rows, which the old bitmap drawing also
;; kept clear of).
;;
;; Sprite shapes live at $4400 (VIC bank 1, pointer value $10 + shape), the pointers at $43F8, the
;; tables beside them and its variables in SPRVAR (galaforce1-c64.cfg). The shared colours, shapes and tables are generated into gen/
;; by tools/make_sprtest.py.
;;
;; The swarm waves (spawn group 45: 32 aliens in 4 rows 19 lines apart) are more than seven sprites can show at once:
;; the aliens a row has too many of are moved down a few lines, or dropped, by spr_build.

.reloc
.segment "SPRTAB"
.include "src-c64/gen/tables.inc"

; (.reloc above: Master-c64.mak.asm's ".org $80D" makes ca65 assemble in absolute mode, where a label is the
; running code address whatever segment it is in - wrong for the segments the linker puts at $4400 and up.)

SPR_PTRS      = $43F8
SPR_N         = 7            ; sprites used for aliens (0-6); sprite 7 is the player's ship
SPR_MAXRAW    = 36           ; objects per frame (the swarm waves have 32 aliens)
SPR_BUF       = SPR_MAXRAW   ; size of one of the two list buffers
SPR_TOP_LINE  = 30
SPR_MUSIC_LINE = 8           ; the music engine's interrupt: after the last sprite of a frame, before the next top
SPR_HC        = 3            ; lines one handler run is assumed to take (5 was tried: no fewer ghosts, and the swarm's aliens were pushed 20-40 lines down)
SPR_DONE      = 17           ; first line after a sprite's 16 lines of data
SPR_DMA_END   = 22           ; first line a sprite's Y may match again (its DMA runs 21 lines)
SPR_YOFF      = 50           ; sprite Y of the first screen line
SPR_MINLINE   = 8            ; objects above this screen line would cover the score bar
SPR_MAXLINE   = 199          ; last screen line an alien can start on: sprites are in front of the bitmap and do not
                             ; damage the flags/lives rows, and the ship can now reach them
SPR_YMAX      = SPR_YOFF + SPR_MAXLINE

.segment "ZP2": zeropage
sz_front:      .res 1        ; 0 or 16: base of the buffer the IRQ reads
sz_fcount:     .res 1
sz_bcount:     .res 1
sz_back_ready: .res 1
sz_bbase:      .res 1
sz_phase:      .res 1
sz_vcount:     .res 1        ; frames, counted by the interrupt at line 8 (the game loop times its passes with it)
sz_sp:         .res 1        ; sprite to program next
sz_ix:         .res 1        ; index (in the front buffer's arrays) of the next object to program
sz_end:        .res 1        ; index just past the front buffer's last object
sz_ncount:     .res 1
sz_oc:         .res 1
sz_vn:         .res 1          ; objects pass 1 found this frame
sz_oi:         .res 1
sz_key:        .res 1
sz_keyy:       .res 1
sz_rw:         .res 1
sz_ty:         .res 1
sz_th:         .res 1
sz_tsh:        .res 1
sz_tt:         .res 1
sz_tmp2:       .res 1
sz_pu:         .res 1
sz_wy:         .res 1        ; index in the back buffer of the next object
sz_alt:        .res 1        ; spr_build_frame: 1 = skip this call

.segment "SPRVAR"
sz_ship_on: .res 1           ; $80 while the ship sprite is shown, else 0
sz_ship_x:  .res 1
sz_ship_xh: .res 1           ; $80 if the ship's hardware X has its 9th bit
sz_ship_y:  .res 1
so_ysp:    .res 2*SPR_BUF
so_x:      .res 2*SPR_BUF
so_xhi:    .res 2*SPR_BUF
so_ptr:    .res 2*SPR_BUF
so_col:    .res 2*SPR_BUF
so_irq:    .res 2*SPR_BUF
sr_y:      .res SPR_MAXRAW
sr_xlo:    .res SPR_MAXRAW
sr_xhi:    .res SPR_MAXRAW
sr_ptr:    .res SPR_MAXRAW
sr_col:    .res SPR_MAXRAW
s_idx:     .res SPR_MAXRAW      ; slots in Y order, kept from frame to frame
s_vld:     .res SPR_MAXRAW      ; per slot: 1 = can be shown this frame, 2 = and already in the list

.segment "SPRITES"
.incbin "src-c64/gen/shapes.bin"

.segment "CODE"

spr_xlo_tab:
.repeat 256, I
    .byte <(24 + 2*I)
.endrepeat
spr_xhi_tab:
.repeat 256, I
    .byte >(24 + 2*I)
.endrepeat
spr_enmask: .byte 0,1,3,7,15,31,63,127,255
spr_bitm:   .byte 1,2,4,8,16,32,64,128
spr_bitn:   .byte $FE,$FD,$FB,$F7,$EF,$DF,$BF,$7F

; spr_init: once, at start-up. Takes the raster interrupt (through the KERNAL's $0314 vector) and turns the
; CIA1 timer interrupt off - the KERNAL's keyboard scan it drives would otherwise write $DC00 behind the
; game's own direct keyboard reads. Leaves interrupts enabled.
spr_init:
    sei
    lda #$7F
    sta $DC0D
    lda $DC0D
    lda #<spr_irq
    sta $0314
    lda #>spr_irq
    sta $0315
    lda #$FF
    sta $D01C               ; multicolour
    lda #0
    sta $D01B               ; in front of the bitmap
    sta $D017
    sta $D01D
    sta $D010
    sta $D015
    lda #SPR_SHARED_A
    sta $D025
    lda #SPR_SHARED_B
    sta $D026
    lda #$10+SPR_SHAPE_SHIP
    sta SPR_PTRS+7
    ldy #SPR_SHAPE_SHIP
    lda spr_own_col,y
    sta $D02E
    jsr spr_reset
    jsr music_init
    lda #SPR_TOP_LINE
    sta $D012
    lda #1
    sta $D019
    sta $D01A
    cli
    rts

; spr_reset: no aliens on screen (title, high scores, a new game).
spr_reset:
    lda #0
    sta sz_front
    sta sz_fcount
    sta sz_bcount
    sta sz_back_ready
    sta sz_phase
    sta sz_ship_on
    sta $D015
    rts

; spr_ship_show: the ship sprite at the cell the game keeps in ship_col/ship_row (hardware X = 24 + 8*col,
; Y = 50 + 8*row). The raster IRQ copies these to the VIC at the top of each frame.
spr_ship_show:
    lda #0
    sta sz_th
    lda ship_col
    asl
    rol sz_th
    asl
    rol sz_th
    asl
    rol sz_th
    clc
    adc #24
    sta sz_ty
    lda sz_th
    adc #0
    lsr                     ; 9th bit -> carry -> bit 7
    lda #0
    ror
    sta sz_th
    lda ship_row
    asl
    asl
    asl
    clc
    adc #SPR_YOFF
    php
    sei                     ; the three values must reach the IRQ together
    sta sz_ship_y
    lda sz_ty
    sta sz_ship_x
    lda sz_th
    sta sz_ship_xh
    lda #$80
    sta sz_ship_on
    plp
    rts

spr_ship_hide:
    lda #0
    sta sz_ship_on
    rts

; spr_build_frame: what the game loop calls once a frame. With many aliens on screen (SPR_HEAVY (6) or more, as the last list had) a
; list costs a good part of a frame, and a game loop pass that runs even a little over waits for the next frame, so passes came out one,
; two and three frames long at random and the aliens skipped ahead. Then the list is built on every other call: the sprites
; move at a steady half rate, the ship, its shots and the rest of the game still run every frame.
SPR_HEAVY = 6
spr_build_frame:
    lda sz_ncount
    cmp #SPR_HEAVY
    bcc sbf_build
    lda sz_alt
    eor #1
    sta sz_alt
    bne sbf_skip
sbf_build:
    jmp spr_build
sbf_skip:
    rts

; spr_build: once a frame. Preserves nothing.
; Pass 1 turns every alien that can be shown into an object kept at its own pool slot (sr_*[slot], s_vld[slot] = 1).
; The order of the objects by Y is kept from frame to frame in s_idx (a list of slots): the aliens move a little
; each frame, so last frame's order is nearly right and only needs its dead entries dropped, the new aliens added
; and an insertion sort that has next to nothing to do. (Sorting from scratch each frame took up to 29000 cycles
; in the swarm waves, two frames.)
spr_build:
    lda #0
    sta sz_back_ready       ; the buffer being written is no longer ready: a swap now must keep the front one
    sta sz_vn
    tax
sb_loop:
    cpx alien_pool_max
    bcs sb_sort
    lda alien_active,x
    beq sb_off
    ldy alien_y,x
    lda spr_ymap,y
    cmp #SPR_MINLINE
    bcc sb_off
    cmp #SPR_MAXLINE+1
    bcs sb_off
    adc #SPR_YOFF           ; (carry is clear here)
    sta sr_y,x
    lda alien_exploding,x
    beq sb_alive
    lda alien_explode_timer,x
    cmp #EXPLOSION_FRAME_COUNT
    bcc :+
    lda #EXPLOSION_FRAME_COUNT-1
:   clc
    adc #12                 ; shapes 12-17: the explosion frames
    jmp sb_shape
sb_alive:
    lda alien_type,x
sb_shape:
    tay                     ; Y = the shape
    clc
    adc #$10                ; sprite pointer: shapes start at $4400
    sta sr_ptr,x
    lda spr_own_col,y
    sta sr_col,x
    ldy alien_x,x            ; hardware X = 24 + 2 * x (colour pixels -> hardware pixels, 9 bits; 24 = the screen's left edge)
    lda spr_xlo_tab,y
    sta sr_xlo,x
    lda spr_xhi_tab,y
    sta sr_xhi,x
    lda #1
    sta s_vld,x
    inc sz_vn
    inx
    jmp sb_loop
sb_off:
    lda #0                  ; not shown
    sta s_vld,x
    inx
    jmp sb_loop
sb_sort:
    ; last frame's order: keep the slots that can still be shown (marked 2), in place
    ldy #0                  ; read position
    sty sz_oc               ; write position = objects kept
sb_cmp:
    cpy sz_ncount           ; (still last frame's count)
    bcs sb_cdone
    ldx s_idx,y
    iny
    cpx alien_pool_max      ; a slot the wave no longer has
    bcs sb_cmp
    lda s_vld,x
    beq sb_cmp
    lda #2
    sta s_vld,x
    txa
    ldx sz_oc
    sta s_idx,x
    inc sz_oc
    jmp sb_cmp
sb_cdone:
    ; aliens that were not in the list (new, or back in range): at the end - none when the ones kept are all there are
    lda sz_oc
    cmp sz_vn
    beq sb_adone
    ldx #0
sb_app:
    cpx alien_pool_max
    bcs sb_adone
    lda s_vld,x
    cmp #1
    bne sb_anext
    txa
    ldy sz_oc
    sta s_idx,y
    inc sz_oc
sb_anext:
    inx
    jmp sb_app
sb_adone:
    lda sz_oc
    sta sz_ncount

    ; insertion sort by sr_y; an element already in place costs one comparison; equal Y keeps its order
    lda #1
    sta sz_oi
sb_so:
    ldx sz_oi
    cpx sz_ncount
    bcs sb_sdone
    ldy s_idx,x
    lda sr_y,y
    sta sz_keyy
    sty sz_key
    ldy s_idx-1,x
    cmp sr_y,y
    bcs sb_inplace          ; not before the one ahead of it
sb_shift:
    lda s_idx-1,x           ; move the greater one up, X = the hole
    sta s_idx,x
    dex
    beq sb_put
    ldy s_idx-1,x
    lda sz_keyy
    cmp sr_y,y
    bcc sb_shift
sb_put:
    lda sz_key
    sta s_idx,x
sb_inplace:
    inc sz_oi
    jmp sb_so
sb_sdone:

    ; final Y (moved down where the sprite or the handler would not be ready), in rank order, into the back buffer.
    ; An object is never earlier than the one before it (that keeps the IRQ chain in order). From the 8th object on it re-uses the
    ; sprite of the one SPR_N before it, so it may not start before that sprite's DMA is over (its Y + SPR_DMA_END; its data is
    ; done SPR_DONE after, which this includes) and not before the previous handler has finished: its line + SPR_HC (it runs)
    ; + SPR_HC + 1 (and a line to spare). Anything that would start below SPR_YMAX is dropped.
    lda sz_front
    eor #SPR_BUF
    sta sz_bbase
    sta sz_wy               ; where the next object goes in the buffer
    lda #0
    sta sz_oc               ; objects placed
    sta sz_oi               ; input rank
sb_fl:
    ldx sz_oi
    cpx sz_ncount
    bcs sb_filled
    inc sz_oi
    ldy s_idx,x
    sty sz_rw               ; the alien's slot
    lda sr_y,y              ; its own Y
    ldy sz_wy
    ldx sz_oc
    beq sb_fs2              ; the first object: nothing before it
    cmp so_ysp-1,y
    bcs sb_fs1
    lda so_ysp-1,y          ; not earlier than the object before
sb_fs1:
    cpx #SPR_N
    bcc sb_fs2
    sta sz_ty
    lda so_ysp-SPR_N,y      ; Y of the object that used this sprite last
    clc
    adc #SPR_DMA_END
    bcs sb_fdrop
    sta sz_tmp2
    lda so_irq-1,y          ; the line of the previous handler
    clc
    adc #SPR_HC*2+1
    bcs sb_fdrop
    cmp sz_tmp2
    bcs sb_fs3
    lda sz_tmp2
sb_fs3:
    cmp sz_ty
    bcs sb_fs2
    lda sz_ty               ; (the earliest line is not later than where it is: it stays)
sb_fs2:
    cmp #SPR_YMAX+1
    bcs sb_fdrop
    sta so_ysp,y
    sta sz_ty
    cpx #SPR_N              ; the first 8 objects are programmed at the top of the frame (no handler); the others by their own
    lda #0                  ; handler, SPR_HC + 1 lines before their Y
    bcc sb_fs4
    lda sz_ty
    sec
    sbc #SPR_HC+1
sb_fs4:
    sta so_irq,y
    ldx sz_rw
    lda sr_xlo,x
    sta so_x,y
    lda sr_xhi,x
    sta so_xhi,y
    lda sr_ptr,x
    sta so_ptr,y
    lda sr_col,x
    sta so_col,y
    inc sz_oc
    inc sz_wy
sb_fdrop:
    jmp sb_fl
sb_filled:
    lda sz_oc
    sta sz_bcount
    lda #1
    sta sz_back_ready
    rts

; SPR_PROGRAM: X = index of the object, sz_sp = the sprite. A macro (used in two places), to save the call and return.
.macro SPR_PROGRAM
.local lo, st
    lda sz_sp
    asl
    tay
    lda so_ysp,x
    sta $D001,y
    lda so_x,x
    sta $D000,y
    ldy sz_sp
    lda so_xhi,x
    beq lo
    lda $D010
    ora spr_bitm,y
    bne st
lo: lda $D010
    and spr_bitn,y
st: sta $D010
    lda so_ptr,x
    sta SPR_PTRS,y
    lda so_col,x
    sta $D027,y
.endmacro

; ---- raster interrupt (entered through the KERNAL's IRQ routine, which has pushed A, X and Y) ------------
spr_irq:
    cld
    lda #1
    sta $D019
    TMIRQ 7                 ; (timing build) yellow: the interrupt that sets up the frame, or the music
    lda sz_phase
    beq si_top
    cmp #2
    bne si_chainj
    inc sz_vcount
    jsr music_frame         ; phase 2: the music, once a frame
    lda #0
    sta sz_phase
    lda #SPR_TOP_LINE
    sta $D012
    jmp si_out
si_chainj:
    jmp si_chain

si_top:
    ; top of frame
    lda sz_back_ready
    beq si_nosw
    lda sz_front
    eor #SPR_BUF
    sta sz_front
    lda sz_bcount
    sta sz_fcount
    lda #0
    sta sz_back_ready
si_nosw:
    ldx sz_fcount
    cpx #SPR_N+1
    bcc :+
    ldx #SPR_N
:   lda spr_enmask,x
    ora sz_ship_on
    sta $D015
    lda #$10+SPR_SHAPE_SHIP ; the ship: sprite 7 (its pointer every frame: clear_screen fills $4000-$43FF)
    sta SPR_PTRS+7
    lda sz_ship_x
    sta $D00E
    lda sz_ship_y
    sta $D00F
    lda $D010
    and #$7F
    ora sz_ship_xh
    sta $D010
    lda #0
    sta sz_sp
    lda sz_front
    sta sz_ix
    clc
    adc sz_fcount
    sta sz_end
si_pt:
    ldx sz_ix
    cpx sz_end
    bcs si_ptdone
    lda sz_sp
    cmp #SPR_N
    bcs si_ptdone
    SPR_PROGRAM
    inc sz_sp
    inc sz_ix
    jmp si_pt
si_ptdone:
    lda sz_fcount
    cmp #SPR_N+1
    bcs si_more
    lda #2                  ; nothing more to multiplex: the next IRQ is the music's, then the next top of frame
    sta sz_phase
    lda #SPR_MUSIC_LINE
    sta $D012
    jmp si_out
si_more:
    lda #0
    sta sz_sp
    lda #1
    sta sz_phase
    ldx sz_ix               ; (the first SPR_N objects are done: it is the 8th)
    lda so_irq,x
    sta $D012
    jmp si_out

si_chain:
    TMIRQ 5                 ; green: a sprite of the chain
si_cl:
    ldx sz_ix
    SPR_PROGRAM
    inc sz_sp
    lda sz_sp
    cmp #SPR_N
    bcc :+
    lda #0
    sta sz_sp
:   inc sz_ix
    ldx sz_ix
    cpx sz_end
    bcs si_cdone
    lda $D012               ; already due (or within 2 lines of it): do it now rather than risk missing the line
    clc
    adc #2
    cmp so_irq,x
    bcs si_cl
    lda so_irq,x
    sta $D012
    jmp si_out
si_cdone:
    lda #2
    sta sz_phase
    lda #SPR_MUSIC_LINE
    sta $D012
si_out:
    TMBACK
    pla
    tay
    pla
    tax
    pla
    rti

