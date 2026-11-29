;;
;; Galaforce 1 ( BBC Micro ) from the original 6502 source code, adapted to assemble using beebasm
;;
;; (c) Kevin Edwards 1986-2019
;;
;; Twitter @KevEdwardsRetro
;;
;; C64 port - startup,
;; title/high-score/demo cycle, and the full game loop: ship movement
;; and firing, real BBC-decoded alien types/spawn waves/flight patterns,
;; collision detection, scoring, lives, wave progression, alien bullets,
;; explosions, and music (see the file header further down, above
;; start_tune, for the music system specifically).
;;
;; The aliens and the ship are hardware sprites (SPRMUX.asm: a raster-interrupt multiplexer; the ship's burst, below, is
;; the exception). Everything else - text, stars, bullets, flags, lives icons, the ship's burst - is plotted as real
;; bitmap pixels in VIC-II MULTICOLOR bitmap mode: bank 1, screen-matrix at $4000 (per-cell colours - hi-nibble and
;; lo-nibble select 2 of the cell's 3 non-background colours, colour RAM's low nibble the 3rd; see clear_screen),
;; bitmap data at $6000 (320x200, 8 bytes/cell, 40x25 cells, 2 bits/pixel = 160 colour-pixels wide).
;; Chosen over standard (hi-res) bitmap mode because C64 multicolour's colour-pixel grid (160 wide) is dimensionally
;; identical to BBC MODE 2's own pixel grid (also 160 wide), so the real BBC font/graphics data maps at NATIVE width,
;; and each cell gets 3 independently-settable colours.
;;
;; Only 3 non-background colours exist at once, and they're set the SAME for every plain background cell
;; (clear_screen). Anything needing more colours (the flags, the lives icon, the ship's burst) gets its OWN per-cell
;; screen-matrix/colour-RAM override instead, and so must fully own whichever cells it's drawn into. Anything that
;; reuses the shared background palette (stars, bullets) draws via XOR instead, needing no per-cell colour writes at
;; all, and CAN move through arbitrary cells freely.
;;
;; The game loop runs once a frame, locked to the raster (it waits for line 250), and everything that moves does so
;; once a pass. The CPU budget is the thing to watch: see tools/test_game_sprites.py (PACE=1, PROF=1) for how long
;; a pass takes.
;;
;; Keyboard input is read directly through the CIA1 keyboard matrix
;; ($DC00 selects a column by clearing its bit; $DC01 then reads that
;; column's row switches, 0 = pressed) - see check_start_key and
;; handle_ship_input for the specific column/row masks in use.
;;
;; Zero-page scratch usage (see ZPWORK.asm) is shared and reused freely
;; across every routine below, not per-routine private state: temp2/
;; temp3/temp4 are typically source-string/dest-bitmap/dest-screen-matrix
;; pointers during printing, or bitmap/screen-matrix/color-RAM addresses
;; elsewhere; colour holds a plain 0-15 foreground value; length and
;; temp1 are loop counters/scratch bytes reused for whatever the current
;; routine needs (a row index, a column, a countdown) - never assume a
;; value in any of these survives a call to another routine.

exec:
    sei

    ; VIC bank 1 ($4000-$7FFF): screen-matrix at $4000 (bank offset 0),
    ; bitmap at $6000 (bank offset $2000, i.e. $D018 bit 3 = 1). MULTICOLOR
    ; bitmap mode: $D011 BMM=1, $D016 MCM=1. Chosen over standard (hi-res)
    ; bitmap mode because C64 multicolor's color-pixel grid (160 wide) is
    ; dimensionally identical to BBC MODE 2's own pixel grid (also 160
    ; wide, also "fat"/double-width pixels) - the real font/graphics data
    ; can map at NATIVE width with no artificial stretching, and each
    ; cell gets 3 independently-settable colors (not just 1), matching
    ; BBC MODE 2's real per-pixel color density far better than hi-res
    ; bitmap did. The cost - shared with every C64 multicolor mode - is
    ; half the hi-res horizontal resolution, screen-wide.
    lda $DD00
    and #$FC
    ora #$02
    sta $DD00
    lda #$08
    sta $D018
    lda #$3B            ; DEN=1,RSEL=1,YSCROLL=3,BMM=1,ECM=0,raster hi=0
    sta $D011
    lda $D016
    ora #$10             ; MCM on
    sta $D016
    lda #$00
    sta $D020            ; border black
    lda #$00
    sta $D021             ; background black

    jsr spr_init               ; sprite multiplexer for the aliens (SPRMUX.asm); enables interrupts
    jsr clear_screen
    jsr draw_title_screen
    jsr star_init

; --- Title / high-score / demo cycle: matches INIT.asm's wait_for_space/
; hsclp/into_demo - title waits up to 256 frames for SPACE or RETURN; on
; timeout, shows the high-score table and waits up to 256 MORE frames; on
; a second timeout, starts the demo. A keypress during either wait starts
; a normal game. Frame counting uses the same "INC, BNE loops, falls
; through on wraparound" trick the BBC source uses (counter is a byte;
; BEQ after 256 increments is a natural wraparound check, no separate
; compare needed) - see title_frame_count. One raster-poll per frame
; (line 250 - below the visible 200 lines, so a single 8-bit compare
; against $D012 is enough) throughout. ---
; title_wait_loop is entered fresh at boot (lives_count/level_ones/score
; are already at their correct defaults then) AND re-entered after a
; game (via check_escape_key or a real game over) - now that gameplay
; mutates lives_count/level_ones/score_digits, they need resetting here
; too, or show_high_scores (which draws them) would show whatever the
; just-finished game ended on instead of the attract-mode defaults.
title_wait_loop:
    jsr spr_reset
    lda demo_flag                ; the title and high-score screens have no music of their own, but after a demo the
    bne twl_music_on             ; demo's goes on through them (demo_flag stays set until a key starts a game)
    jsr music_stop
twl_music_on:
    lda #3
    sta lives_count
    lda #1
    sta level_ones
    lda #0
    jsr reset_score

    lda #0
    sta title_frame_count
twl_loop:
    lda #250
twl_wait_raster:
    cmp $D012
    bne twl_wait_raster
    jsr movestars
    jsr demo_music
    jsr check_start_key
    beq manual_game_start
    inc title_frame_count
    bne twl_loop

; --- High scores: same idle-timeout structure as the title wait above,
; on its own fresh screen (own star field too, matching srlp/movestars
; being called throughout the BBC's hsclp loop, not just the title). ---
show_high_scores:
    jsr clear_screen
    jsr draw_high_score_table
    jsr draw_score_bar
    jsr draw_sound_indicator
    jsr draw_level_flags
    jsr draw_lives_icons
    jsr star_init
    lda #0
    sta title_frame_count
hs_loop:
    lda #250
hs_wait_raster:
    cmp $D012
    bne hs_wait_raster
    jsr movestars
    jsr demo_music
    jsr check_start_key
    beq manual_game_start
    inc title_frame_count
    bne hs_loop

; --- Demo: marks demo_flag and drops straight into game_start - real
; input is simulated instead of read (see process_demo, demo_process_fire,
; and handle_ship_input's demo branch), so this plays itself the same way
; a keypress-started game runs, just driven by demo_direction instead of
; the keyboard. into_demo's real starting-wave logic (rand() AND 7)
; belongs here once there's more than the fixed wave-0 spawn table
; (init_alien_wave) to select from. ---
start_demo:
    jsr demo_rand
    and #7                  ; into_demo: a random start wave, 0-7
    sta start_wave
    lda #1
    sta demo_flag
    lda #0
    sta dem_section
    lda #255                ; matches INIT.asm's own "LDX#&FF:STXdemo_count"
    sta demo_count           ; - forces process_demo to pick a fresh random
    jmp game_start            ; direction/count on its first call, not carry
                               ; over whatever demo_count was left at before

; manual_game_start: a keypress during the title or high-score wait -
; real play, not demo. game_start itself doesn't touch demo_flag (it's
; also entered from start_demo, which needs it left set to 1).
manual_game_start:
    lda #0
    sta demo_flag
    sta start_wave           ; a real game starts at wave 0

; --- Game start: wipe the screen, fresh stars, drop the ship in at its
; start column, and draw the score bar / level flags / lives icon on the
; now-blank game screen (clear_screen wiped them along with everything
; else). ---
game_start:
    lda #0                   ; (clear_screen below wipes any zone message that was up)
    sta msg_active
    sta comp_on
    sta sixteen_flag         ; restart: "STAsixteen_flag" (+ve: the completion message may be shown)
    lda #$FF
    sta t_row
    sta t_row+1
    jsr spr_reset
    jsr clear_screen
    jsr star_init

    ; clear_screen wiped the bitmap, but a bullet or bomb still in flight (the demo ended mid-shot) is still marked
    ; active and would carry on into the new game, a stray shot on the blank screen
    lda #0
    ldx #BULLET_COUNT-1
gs_clr_bullets:
    sta bullet_active,x
    dex
    bpl gs_clr_bullets
    ldx #ALIEN_BULLET_COUNT-1
gs_clr_abullets:
    sta alien_bullet_active,x
    dex
    bpl gs_clr_abullets
    sta alien_bullet_live_count

    lda #3
    sta lives_count
    lda start_wave           ; wave 0 (the demo: a random one); the level number is the wave + 1
    sta c64_curwave
    clc
    adc #1
    sta level_ones
    lda #0
    sta xlife_given
    sta game_state
    jsr reset_score

    jsr draw_score_bar
    jsr draw_sound_indicator
    jsr draw_level_flags
    jsr draw_lives_icons
    jsr init_alien_wave
    lda #SHIP_START_COL
    sta ship_col
    jsr ship_home_row
    sta ship_row
    jsr draw_ship

    lda #0
    sta fire_delay

    lda demo_flag            ; the demo has no start tune, as in the original
    bne gs_no_tune
    lda #MUS_START
    jsr music_start
gs_no_tune:
    jsr show_zone_message    ; INIT.asm's first_life: "ENTERING ZONE n"

; The game loop runs one pass a frame, starting at raster line 250 (below the picture). A pass that finishes early waits for the next
; frame's line 250, as it always did. One that runs LATE starts the next at once: it used to wait for the next line 250 all the same,
; so a pass only a few lines over cost two whole frames, and every pass a little over a frame's worth of work ran at half speed,
; the aliens skipping ahead. Now the game slows down in proportion to the overrun instead, as the BBC's does. (gl_pass_c: the frame
; counter at the start of the last pass; a pass is late when it is two frames on, or one frame on and the raster is past line 250.)
game_loop:
    TMCOL 0                    ; black: waiting for the next frame
    lda sz_vcount
    sec
    sbc gl_pass_c
    cmp #2
    bcs gl_go                  ; two frames or more: late
    cmp #1
    beq gl_one
gl_w0:                         ; not even a frame yet: wait for the next one to begin (the counter ticks at line 8)
    lda sz_vcount
    cmp gl_pass_c
    beq gl_w0
gl_one:
    lda $D011                  ; a frame has begun: on to line 250, unless the raster is there or past it already
    bmi gl_go
    lda $D012
    cmp #250
    bcs gl_go
gl_w250:
    lda $D011
    bmi gl_go                  ; (raster lines 256 and up)
    lda $D012
    cmp #250
    bcc gl_w250
gl_go:
    lda sz_vcount
    sta gl_pass_c

    TMCOL 2                    ; (timing build) red: the sprite list
    jsr spr_build_frame
    TMCOL 6                    ; blue: the rest of the pass        ; next frame's sprite list, from the alien pool as the last frame left it (every other frame when there are many aliens)

    lda demo_flag            ; any start key ends the demo and starts a real game
    beq gl_not_demo
    jsr check_start_key
    bne gl_not_demo
    jsr music_stop
    jmp manual_game_start
gl_not_demo:
    jsr check_escape_key
    bne gl_no_escape
    lda demo_flag
    beq gl_give_up
    jmp game_loop_escape     ; out of branch range - see pas_next's
                              ; matching comment on why
gl_give_up:
    lda game_state
    cmp #GS_PLAYING
    bne gl_no_escape
gl_icons:                    ; ROUT4.asm's escape: no ships left (their icons go), then the ship crashes
    lda lives_count
    beq gl_icons_done
    dec lives_count
    jsr redraw_lives_after_loss
    jmp gl_icons
gl_icons_done:
    jsr ship_crash
gl_no_escape:

    ; P toggles a full freeze (stars/music/gameplay all skipped below) -
    ; added for taking clean screenshots, not a real BBC feature. Edge-
    ; edge-detected, so holding P
    ; down doesn't just flicker the pause state every frame.
    jsr check_pause_key
    beq gl_pause_pressed
    lda #0
    sta pause_key_prev
    jmp gl_pause_checked
gl_pause_pressed:
    lda pause_key_prev
    bne gl_pause_checked
    lda #1
    sta pause_key_prev
    lda game_paused
    eor #1
    sta game_paused
    jsr toggle_pause_letter      ; ROUT1.asm's pause: the P letter
gl_pause_checked:
    lda game_paused
    beq gl_not_paused
    jmp game_loop
gl_not_paused:

    jsr check_sound_key
.ifdef CHEAT
    jsr check_cheats
.endif
    TMCOL 1                      ; (timing build: white = the stars)
    jsr movestars
    TMCOL 6
    jsr demo_music

    lda game_state
    cmp #GS_SHIP_EXPLODING
    bcc gl_not_exploding
    jmp gl_exploding            ; exploding, or the game is over
gl_not_exploding:

    lda msg_active           ; ROUT4.asm's message_loop: the ship, its bullets and the stars carry on, the aliens wait
    beq gl_no_message
    jsr process_demo
    jsr handle_ship_input
    jsr fire_bullet_if_requested
    jsr demo_process_fire
    jsr move_bullets
    jsr message_tick
    jmp game_loop
gl_no_message:
    TMCOL 3                      ; cyan = the ship and its bullets
    jsr process_demo
    jsr check_xlife
    jsr handle_ship_input
    jsr fire_bullet_if_requested
    jsr demo_process_fire
    jsr move_bullets
    TMCOL 4                      ; purple = the aliens' bullets
    jsr move_alien_bullets
    jsr random_alien_bomb

    ; A collision below may call ship_crash, which sets game_state to
    ; GS_SHIP_EXPLODING mid-frame - skip try_load_next_group in that
    ; case (real ALIENS1.asm's own "LDAmyst:BPLinit_new_al2" gate - it
    ; would otherwise see the just-cleared alien pool/counters as "ready
    ; for the next group" and load it while the ship's explosion is
    ; still playing, before it's even respawned).
    lda game_state
    cmp #GS_PLAYING
    bne game_loop_no_wave_check
    TMCOL 8                      ; orange = the aliens' movement
    jsr try_load_next_group
game_loop_no_wave_check:
    TMCOL 8
    jsr alien_move_tick
    TMCOL 9                      ; brown = ship bullets against aliens
    jsr check_bullet_alien_collisions
    TMCOL 15                     ; light grey = the aliens against the ship
    jsr check_alien_bullet_ship_collision
    jsr check_alien_ship_collision
    TMCOL 6
    jmp game_loop
gl_exploding:
    lda game_state
    cmp #GS_GAME_OVER
    beq gl_over                  ; already over: just wait for the tune
    jsr ship_explode_tick_throttled
    lda game_state
    cmp #GS_GAME_OVER
    bne gl_again
gl_over:
    lda demo_flag                ; the demo's own game over goes straight back to the title cycle
    bne game_loop_escape
    jsr music_busy               ; the game-over tune plays out first, as in the original
    beq game_loop_escape
gl_again:
    jmp game_loop
; game_loop_escape: reached either via a real game over (ship out of
; lives, game_state already GS_GAME_OVER) or the RUN/STOP debug escape
; (game_state still GS_PLAYING, mid-game - see check_escape_key's own
; comment, a testing shortcut with no real equivalent). Only run the
; real high-score check (hs_try_insert) on an actual game over - real
; HIGH.asm's ahigh has no "quit early" concept to match against, and it
; would be misleading to score-check an arbitrary mid-game escape.
game_loop_escape:
    lda demo_flag                ; a demo's music goes on through the title cycle; a game's stops
    bne gle_music_on
    jsr music_stop
gle_music_on:
    jsr hide_zone_message
    ldx #0                       ; (GAME OVER is in slot 0 without the message being up)
    jsr txt_hide
    jsr spr_reset                ; no aliens or ship on the title and high-score screens
    lda game_state
    cmp #GS_GAME_OVER
    bne gle_to_title
    lda demo_flag                ; the demo has no high score to enter
    bne gle_to_title
    jsr hs_qualifies             ; HIGH.asm's ahigh: the table only comes up for a new high score
    beq gle_to_title
    ; Clear and draw the table BEFORE hs_try_insert, not after - if it
    ; decides to insert, hs_enter_name's live per-keystroke redraws
    ; (hs_draw_row) need the existing rows already on screen to look
    ; right while typing, matching real HIGH.asm's own ah9 ordering
    ; (JSRpht, THEN JSRgnam, THEN JMPpht again once done).
    jsr clear_screen
    jsr draw_high_score_table
    jsr hs_try_insert
gle_to_title:
    ; INIT.asm's wait_for_space, whichever way the game ended (a demo included): the main screen for 256 frames, then the
    ; high scores for 256 (title_wait_loop runs on into show_high_scores and that into start_demo), then the next demo
    jsr clear_screen
    jsr draw_title_screen
    jsr star_init
    jmp title_wait_loop

; title_frame_count was previously declared inline between game_start's
; last jsr and game_loop:, with no branch/jump separating them - since
; game_start falls straight through into game_loop (no rts), the CPU was
; executing this byte's VALUE (0) as an instruction on every single
; entry into gameplay: opcode $00 is BRK, a software interrupt that
; fires unconditionally (the SEI at the top of exec masks hardware IRQs,
; not BRK) and jumps through the IRQ/BRK vector - landing in KERNAL code
; never written to expect it. This is very likely the real cause of the
; "freezes immediately on entering gameplay" reports. Relocated here,
; well clear of any fall-through path (this is only ever reached via the
; jmp above, never by falling off the end of something).
title_frame_count:
 .byte 0
gl_pass_c:
 .byte 0
tm_cur:
 .byte 0

; demo_music: ROUT4/INIT.asm's dem_sound - while the demo plays, each time its tune has ended the next section's tune
; starts. dem_section counts 7 down to 0 and wraps; dem_tunes is the original's dem_table (offsets 21, 21, 42, 42, 49,
; 49, 56, 56 = tunes 3, 3, 6, 6, 7, 7, 8, 8, indexed by the section, so played in the reverse of that order).
dem_section:
 .byte 0
dem_tunes:
 .byte MUS_DEMO_D,MUS_DEMO_D,MUS_DEMO_C,MUS_DEMO_C,MUS_DEMO_B,MUS_DEMO_B,MUS_DEMO_A,MUS_DEMO_A
demo_music:
    lda demo_flag
    beq dm_rts
    jsr music_busy
    bne dm_rts
    dec dem_section
    bpl dm_ok
    lda #7
    sta dem_section
dm_ok:
    ldx dem_section
    lda dem_tunes,x
    jmp music_start
dm_rts:
    rts

; ---- Text that comes and goes on the playing screen: the zone message, the completion message, GAME OVER, the name prompt.
; The original XOR-prints a string and prints it again to take it away. Here the text is ORA'd into the bitmap (that is
; print_bitmap_line) and taken away by clearing its cells, so for as long as it is up its row counts as protected
; (STARS.asm's is_row_protected looks at t_row): no star or bullet is drawn into it. Two texts can be up at once (slots 0
; and 1: the zone message and, below it, the completion message).
;
; The positions are the original's CHARP.asm strings: the BBC address gives the character row and the 2-pixel byte
; column, so the pixel column is 2 x byte; a C64 cell is 4 pixels wide, so an odd byte column starts 2 pixels into its cell
; (print_bitmap_line_off2). Rows are scaled 256 -> 200 lines like the other texts (BBC row 22 -> 16, 8 -> 6, 13 -> 10).
t_row:   .byte $FF,$FF               ; per slot: the protected row while the text is up, else $FF
t_blo:   .byte 0,0                   ; bitmap address of the first cell
t_bhi:   .byte 0,0
t_mlo:   .byte 0,0                   ; screen-matrix address of the first cell
t_mhi:   .byte 0,0
t_n:     .byte 0,0                   ; cells it may touch

; bullets_off_row: A = a row a text is about to go over. Any ship or alien bullet drawn in it is erased first: once the
; row is protected nothing is drawn or erased there, so a bullet left in it stayed on screen under the text until the
; text went (seen at the end of a wave, under ENTERING ZONE). The bullets carry on; they are drawn again past the row.
; Preserves X, Y and temp3.
bullets_off_row:
    sta temp1
    stx bor_x
    sty bor_y
    jsr is_row_protected         ; already protected: nothing of theirs is drawn there
    lda star_row_protected
    bne bor_done
    lda temp3
    pha
    lda temp3+1
    pha
    ldx #BULLET_COUNT-1
bor_b:
    lda bullet_active,x
    beq bor_bn
    lda bullet_row,x
    cmp temp1
    bne bor_bn
    jsr draw_bullet_x            ; (XOR: takes it off)
bor_bn:
    dex
    bpl bor_b
    ldx #ALIEN_BULLET_COUNT-1
bor_a:
    lda alien_bullet_active,x
    beq bor_an
    lda alien_bullet_row,x
    cmp temp1
    bne bor_an
    jsr draw_alien_bullet_x
bor_an:
    dex
    bpl bor_a
    pla
    sta temp3+1
    pla
    sta temp3
bor_done:
    ldx bor_x
    ldy bor_y
    rts
bor_x: .byte 0
bor_y: .byte 0

; txt_show: X = slot, A = cells it may touch, Y = 0 or 1 (1: the first letter starts 2 pixels into its cell),
; temp2 = the string, temp3 = bitmap address and temp4 = matrix address of the first cell, colour = its colour.
; The caller then puts the row in t_row,x.
txt_show:
    sta t_n,x
    lda temp3
    sta t_blo,x
    lda temp3+1
    sta t_bhi,x
    lda temp4
    sta t_mlo,x
    lda temp4+1
    sta t_mhi,x
    cpy #0
    bne ts_off2
    jmp print_bitmap_line        ; (it moves any star in those cells out of the way)
ts_off2:
    jmp print_bitmap_line_off2

; txt_hide: X = slot. The text goes (bitmap cells and their colours back to the plain background), stars that were moved
; out of the way come back, and a bullet in the row - never drawn there - is dropped. Safe when it is not up.
txt_hide:
    lda t_row,x
    cmp #$FF
    beq th_rts
    stx th_slot
    lda t_blo,x
    sta temp2
    lda t_bhi,x
    sta temp2+1
    lda t_n,x
    asl a
    asl a
    asl a
    tay
    dey
    lda #0
th_clr:
    sta (temp2),y
    dey
    cpy #$FF
    bne th_clr
    lda t_mlo,x
    sta temp2
    lda t_mhi,x
    sta temp2+1
    ldy t_n,x
    dey
    lda #$73                     ; clear_screen's background cell colours
th_mat:
    sta (temp2),y
    dey
    bpl th_mat
    ldx #BULLET_COUNT-1
    ldy th_slot
th_bul:
    lda bullet_active,x
    beq th_bnext
    lda bullet_row,x
    cmp t_row,y
    bne th_bnext
    lda #0
    sta bullet_active,x
th_bnext:
    dex
    bpl th_bul
    ldx th_slot
    lda t_blo,x
    sta sce_range_lo
    lda t_bhi,x
    sta sce_range_hi
    lda t_n,x
    asl a
    asl a
    asl a
    sta sce_range_len
    jsr star_restore_range
    ldx th_slot
    lda #$FF
    sta t_row,x
th_rts:
    rts
th_slot: .byte 0

; ---- The zone message. ROUT4.asm's message_loop: at the start of every life and wave "ENTERING ZONE nn" is printed
; (CHARP.asm's entering_wave: glyph codes, 16 of them, nn = the wave + 1, tens and ones as the digit glyphs), the
; ship, its bullets and the stars carry on for 256 passes of the loop while the aliens wait, then the text is taken
; away. Those 256 passes take the BBC 4.03 s (counted headless: 8,049,591 cycles at 2 MHz); here it is 200 ticks of the
; 50 Hz clock. &5108 = character row 13, byte 17: pixel 34, row 10 here, white (the BBC's colour 63).
MSG_ROW    = 10
MSG_CELLS  = 25                      ; pixels 34-129 = cells 8-32
MSG_TICKS  = 200
MSG_BITMAP = $6000 + MSG_ROW*320 + 8*8
MSG_MATRIX = $4000 + MSG_ROW*40 + 8
msg_active: .byte 0
msg_left:   .byte 0
msg_last:   .byte 0
msg_elapsed: .byte 0
start_wave: .byte 0                  ; the wave a new game starts on: 0, or the demo's random one
msg_str:
    .byte 14,23,29,14,27,18,23,16,38,35,24,23,14,38   ; ENTERING ZONE<space>
msg_digits:
    .byte 0,0,$FF                                     ; the wave + 1: tens, ones

; The completion message (ROUT4.asm's completion_message, CHARP.asm's finish1-3): on arriving at wave 16, 32 and 48 (and
; not again if a ship is lost there: sixteen_flag), SATURN, BATTERY and TURBO appear under the zone message, in
; the BBC's colour 9, which flashes red and cyan (the OS's default flash, 25 frames each = 25 ticks here: neither the
; source nor the loader sets another). Row 16 on the BBC, 12 here.
sixteen_flag: .byte 0                ; $FF once the completion message has been shown for this wave
comp_on:    .byte 0
comp_col:   .byte 0
comp_left:  .byte 0
COMP_FLASH = 25
COMP_ROW   = 12
comp_str_lo: .byte <comp_str0, <comp_str1, <comp_str2
comp_str_hi: .byte >comp_str0, >comp_str1, >comp_str2
comp_col_x: .byte 16, 15, 17         ; first cell: the BBC pixels 64, 60 and 68
comp_cells: .byte 9, 11, 8           ; 6, 7 and 5 letters of 6 pixels
comp_str0: .byte 28,10,29,30,27,23,$FF               ; SATURN
comp_str1: .byte 11,10,29,29,14,27,34,$FF            ; BATTERY
comp_str2: .byte 29,30,27,11,24,$FF                  ; TURBO

show_zone_message:
    lda c64_curwave
    clc
    adc #1                       ; message_loop: "SEC:LDXcurwave:INX:TXA", then the tens by repeated subtraction
    ldy #$FF
szm_div:
    iny
    cmp #10
    bcc szm_got
    sbc #10
    bcs szm_div
szm_got:
    sty msg_digits
    sta msg_digits+1
    lda #<msg_str
    sta temp2
    lda #>msg_str
    sta temp2+1
    lda #<MSG_BITMAP
    sta temp3
    lda #>MSG_BITMAP
    sta temp3+1
    lda #<MSG_MATRIX
    sta temp4
    lda #>MSG_MATRIX
    sta temp4+1
    lda #1
    sta colour
    ldx #0
    ldy #1                       ; byte 17 = pixel 34 = 2 pixels into cell 8
    lda #MSG_CELLS
    pha
    lda #MSG_ROW
    jsr bullets_off_row
    pla
    jsr txt_show
    lda #MSG_ROW
    sta t_row
    jsr show_completion
    lda #MSG_TICKS
    sta msg_left
    lda m_clock
    sta msg_last
    lda #1
    sta msg_active
    rts

; show_completion: the completion message, if this wave has one and it has not been shown yet.
show_completion:
    lda c64_curwave
    and #15
    bne sc_none
    lda c64_curwave
    lsr a
    lsr a
    lsr a
    lsr a
    beq sc_none                  ; wave 0
    sec
    sbc #1                       ; wave 16, 32, 48 -> 0, 1, 2
    cmp #3
    bcs sc_none                  ; finish4 is empty
    ldx sixteen_flag
    bmi sc_none
    tax
    lda comp_str_lo,x
    sta temp2
    lda comp_str_hi,x
    sta temp2+1
    lda comp_col_x,x             ; first cell: bitmap = $6000 + COMP_ROW*320 + 8*cell, matrix = $4000 + COMP_ROW*40 + cell
    sta temp4
    asl a
    asl a
    asl a                        ; cell * 8 (at most 17 * 8: one byte, and no carry into the high byte)
    clc
    adc #<($6000 + COMP_ROW*320)
    sta temp3
    lda #>($6000 + COMP_ROW*320)
    adc #0
    sta temp3+1
    lda temp4
    clc
    adc #<($4000 + COMP_ROW*40)  ; (no carry either: $E0 + 17)
    sta temp4
    lda #>($4000 + COMP_ROW*40)
    sta temp4+1
    lda #2                       ; the flash starts on its first colour, red
    sta colour
    sta comp_col
    lda comp_cells,x
    pha
    ldx #1
    ldy #0
    pla
    pha
    lda #COMP_ROW
    jsr bullets_off_row
    pla
    jsr txt_show
    lda #COMP_ROW
    sta t_row+1
    lda #COMP_FLASH
    sta comp_left
    lda #1
    sta comp_on
sc_none:
    rts

; message_tick: once a pass while the message is up; makes the completion message flash and takes the message away
; when its time has run out.
message_tick:
    lda m_clock
    tax
    sec
    sbc msg_last
    stx msg_last
    sta msg_elapsed
    lda comp_on
    beq mt_noflash
    lda comp_left
    sec
    sbc msg_elapsed
    bcs mt_flash_keep
    lda comp_col                 ; its time is up: the other colour
    eor #1                       ; 2 <-> 3
    sta comp_col
    lda t_mlo+1
    sta temp2
    lda t_mhi+1
    sta temp2+1
    ldy t_n+1
    dey
mt_fill_loop:
    lda comp_col
    sta (temp2),y
    dey
    bpl mt_fill_loop
    lda #COMP_FLASH
mt_flash_keep:
    sta comp_left
mt_noflash:
    lda msg_left
    sec
    sbc msg_elapsed
    bcc hide_zone_message
    sta msg_left
    bne mt_rts
    jmp hide_zone_message
mt_rts:
    rts

; hide_zone_message: both texts go. Safe to call when they are not up. (The completion message, once taken away, is not
; shown again at this wave: completion_message's second call sets sixteen_flag.)
hide_zone_message:
    lda msg_active
    beq hzm_rts
    lda #0
    sta msg_active
    ldx #0
    jsr txt_hide
    ldx #1
    jsr txt_hide
    lda comp_on
    beq hzm_rts
    lda #0
    sta comp_on
    lda #$FF
    sta sixteen_flag
hzm_rts:
    rts

; GAME OVER (ROUT4.asm's game_over_loop, CHARP.asm's gameover: BBC byte 27 of row 11 = pixel 54, row 8 here, cyan) while the
; game-over tune plays. game_loop_escape clears the screen afterwards.
GO_ROW = 8
game_over_str: .byte 16,10,22,14,38,24,31,14,27,$FF  ; GAME OVER
show_game_over:
    lda #<game_over_str
    sta temp2
    lda #>game_over_str
    sta temp2+1
    lda #<($6000 + GO_ROW*320 + 13*8)
    sta temp3
    lda #>($6000 + GO_ROW*320 + 13*8)
    sta temp3+1
    lda #<($4000 + GO_ROW*40 + 13)
    sta temp4
    lda #>($4000 + GO_ROW*40 + 13)
    sta temp4+1
    lda #3
    sta colour
    ldx #0
    ldy #1
    lda #14
    pha
    lda #GO_ROW
    jsr bullets_off_row
    pla
    jsr txt_show
    lda #GO_ROW
    sta t_row
    rts

; ENTER YOUR NAME (HIGH.asm's ahigh: zc printed before the name is typed and again to take it away; &3D00 = row 5, byte 16 =
; pixel 32, row 4 here, cyan), while a new high score's name is being typed.
NAME_ROW = 4
name_str: .byte 14,23,29,14,27,38,34,24,30,27,38,23,10,22,14,$FF   ; ENTER YOUR NAME
show_name_prompt:
    lda #<name_str
    sta temp2
    lda #>name_str
    sta temp2+1
    lda #<($6000 + NAME_ROW*320 + 8*8)
    sta temp3
    lda #>($6000 + NAME_ROW*320 + 8*8)
    sta temp3+1
    lda #<($4000 + NAME_ROW*40 + 8)
    sta temp4
    lda #>($4000 + NAME_ROW*40 + 8)
    sta temp4+1
    lda #3
    sta colour
    ldx #0
    ldy #0
    lda #23
    pha
    lda #NAME_ROW
    jsr bullets_off_row
    pla
    jsr txt_show
    lda #NAME_ROW
    sta t_row
    rts

; The pause letter (ROUT1.asm's pause: paustxt, a P printed at &7FE8 while the game is paused, printed again to take it
; away): BBC byte 77 of row 31 = pixel 154, the bottom row, cells 38-39, cyan. It shares cell 38 with the end of the sound
; letter, so taking it away redraws that.
pause_str: .byte 25,$FF
toggle_pause_letter:
    lda game_paused
    beq tpl_off
    lda #<pause_str
    sta temp2
    lda #>pause_str
    sta temp2+1
    lda #<($6000 + 24*320 + 38*8)
    sta temp3
    lda #>($6000 + 24*320 + 38*8)
    sta temp3+1
    lda #<($4000 + 24*40 + 38)
    sta temp4
    lda #>($4000 + 24*40 + 38)
    sta temp4+1
    lda #3
    sta colour
    jmp print_bitmap_line_off2
tpl_off:
    lda #0
    ldx #15
tpl_clr:
    sta $6000 + 24*320 + 38*8,x
    dex
    bpl tpl_clr
    lda #$73
    sta $4000 + 24*40 + 38
    sta $4000 + 24*40 + 39
    jmp draw_sound_indicator

; check_escape_key: RUN/STOP, the original's ESCAPE: in a game it gives up (loses every ship, as ROUT4.asm's
; escape does); in the demo it goes back to the title. Returns with the Z flag set if held, same convention as
; check_start_key.
check_escape_key:
    lda #$7F               ; clear bit7: select column 7 (same column as SPACE)
    sta $DC00
    lda $DC01
    and #$80                 ; row bit 7 = RUN/STOP
    rts

; check_start_key: returns with the Z flag set (BEQ taken by the caller)
; if SPACE or RETURN is currently held, clear otherwise. See the C64
; keyboard matrix note by handle_ship_input for how CIA1 is used here.
check_start_key:
    jsr read_joystick        ; the fire button of a joystick in port 2 starts too
    and #$10
    beq csk_pressed
    lda #$7F              ; clear bit7: select column 7 (SPACE's column)
    sta $DC00
    lda $DC01
    and #$10                ; row bit 4 = SPACE
    beq csk_pressed
    lda #$FE              ; clear bit0: select column 0 (RETURN's column)
    sta $DC00
    lda $DC01
    and #$02                ; row bit 1 = RETURN
    beq csk_pressed
    lda #1
    rts
csk_pressed:
    lda #0
    rts

check_pause_key:
    lda #$DF              ; clear bit5: select column 5 (P's column)
    sta $DC00
    lda $DC01
    and #$02                ; row bit 1 = P
    rts

; handle_ship_input: polls Z/X (left/right), ";" or "=" (up) and "/" (down) via the CIA1 keyboard matrix ($DC00
; selects a column by clearing its bit; $DC01 then reads that column's row switches, 0 = pressed), or the joystick
; in port 2 (both are read), and moves the ship one cell per call, throttled to every
; SHIP_MOVE_SLOWDOWN'th call. The ship is a sprite, so a move is just a new position (draw_ship).
;
; "Up" is ";" (the physically right key on a C64 keyboard) or "=" (where VICE's default keymap lands a host
; apostrophe) - see hsi_check_up.
SHIP_MOVE_SLOWDOWN = 4

handle_ship_input:
    inc ship_move_count
    lda ship_move_count
    cmp #SHIP_MOVE_SLOWDOWN
    bcs hsi_slowdown_ok    ; routine's grown too big for a direct branch
    jmp hsi_done            ; to hsi_done, so invert-and-jump instead
hsi_slowdown_ok:
    lda #0
    sta ship_move_count

    ; Demo mode reads no keys at all (ROUT3.asm's ok_to_move: real input
    ; is entirely skipped via "BITdemo_flag:BPLmanual_control" when demo
    ; is active) - it's driven purely by demo_direction (see process_demo)
    ; and is left/right only, same as the source (the up/down half of its
    ; movement decision, temp3+1, is never touched in the demo branch).
    lda demo_flag
    beq hsi_not_demo
    jmp hsi_demo_move
hsi_not_demo:
    jsr hsi_joystick        ; the joystick and the keys both work (the original's K switch is not needed: the C64's
                            ; joystick is digital and does not drift)

    lda #$FD               ; clear bit1: select column 1 (Z's column)
    sta $DC00
    lda $DC01
    and #$10                 ; row bit 4 = Z
    bne hsi_check_x
    lda ship_col
    cmp #SHIP_MIN_COL
    beq hsi_check_x
    jsr erase_ship
    dec ship_col
    jsr draw_ship

hsi_check_x:
    lda #$FB               ; clear bit2: select column 2 (X's column)
    sta $DC00
    lda $DC01
    and #$80                 ; row bit 7 = X
    bne hsi_check_up
    lda ship_col
    cmp #SHIP_MAX_COL
    beq hsi_check_up
    jsr erase_ship
    inc ship_col
    jsr draw_ship

; "Up" accepts either of two keys, both in C64 keyboard column 6:
; ";" (bit2) - the physically correct key on a real C64 keyboard, and
; "=" (bit5) - where VICE's default keymap tends to land a host
; apostrophe press, going by physical keyboard position (right of ";"
; on both a PC and a C64 keyboard).
hsi_check_up:
    lda #$BF               ; clear bit6: select column 6 (";" and "="'s column)
    sta $DC00
    lda $DC01
    and #$04                  ; row bit 2 = ";"
    beq hsi_up_pressed
    lda $DC01
    and #$20                  ; row bit 5 = "="
    bne hsi_check_down
hsi_up_pressed:
    lda ship_row
    cmp #SHIP_MIN_ROW
    beq hsi_check_down
    jsr erase_ship
    dec ship_row
    jsr draw_ship

hsi_check_down:
    lda #$BF               ; clear bit6: select column 6 ("/"'s column)
    sta $DC00
    lda $DC01
    and #$80                  ; row bit 7 = "/"
    bne hsi_done
    lda ship_row
    cmp #SHIP_MAX_ROW
    beq hsi_done
    jsr erase_ship
    inc ship_row
    jsr draw_ship

    jmp hsi_done

; hsi_demo_move: demo_direction's sign is the whole decision (BBC checks
; it with BMI/BPL; bit7 here is the same check) - negative drifts left,
; positive drifts right. Bounces off either edge by flipping
; demo_direction instead of moving, matching ROUT3.asm's
; "ship_hasnt_moved: EOR#&80" (there, that's reached when xycalc finds
; the ship's new screen position unchanged; here, the clamp itself is
; the "didn't move" signal, so the flip happens at the same spot).
hsi_demo_move:
    lda demo_direction
    bmi hsi_demo_left
    lda ship_col
    cmp #SHIP_MAX_COL
    beq hsi_demo_flip
    jsr erase_ship
    inc ship_col
    jsr draw_ship
    jmp hsi_done
hsi_demo_left:
    lda ship_col
    cmp #SHIP_MIN_COL
    beq hsi_demo_flip
    jsr erase_ship
    dec ship_col
    jsr draw_ship
    jmp hsi_done
hsi_demo_flip:
    lda demo_direction
    eor #$80
    sta demo_direction

hsi_done:
    rts

; hsi_joystick: the ship follows a joystick in port 2 (bit 0 up, 1 down, 2 left, 3 right; 0 = pressed), the same moves
; as the keys.
hsi_joystick:
    jsr read_joystick
    sta joy_bits
    and #$04
    bne hj_right
    lda ship_col
    cmp #SHIP_MIN_COL
    beq hj_right
    dec ship_col
hj_right:
    lda joy_bits
    and #$08
    bne hj_up
    lda ship_col
    cmp #SHIP_MAX_COL
    beq hj_up
    inc ship_col
hj_up:
    lda joy_bits
    and #$01
    bne hj_down
    lda ship_row
    cmp #SHIP_MIN_ROW
    beq hj_down
    dec ship_row
hj_down:
    lda joy_bits
    and #$02
    bne hj_done
    lda ship_row
    cmp #SHIP_MAX_ROW
    beq hj_done
    inc ship_row
hj_done:
    jsr draw_ship
    rts

; read_joystick: A = the port 2 joystick, bit 0 up, 1 down, 2 left, 3 right, 4 fire, 0 = pressed. (Setting the keyboard
; column lines high first stops the keyboard matrix reaching the port.)
read_joystick:
    lda #$FF
    sta $DC00
    lda $DC00
    rts

joy_bits:
 .byte 0
ks_prev_s:
 .byte 0

; ---- test build only (make test-build): cheat keys ----------------------------------------------------------------------
;   1  skip to the next wave      2  an extra ship      3  invulnerable on/off (the border turns red)
;   4  +10000 points (20000 gives the extra life, as in a real game)
.ifdef CHEAT
cheat_god:
 .byte 0
cheat_prev:
 .res 4

; cheat_key: A = column select, X = row mask, Y = index in cheat_prev; returns Z clear for one pass per press.
cheat_key:
    sta $DC00
    txa
    and $DC01
    bne ck_up
    lda cheat_prev,y
    bne ck_no
    lda #1
    sta cheat_prev,y
    rts                      ; Z clear: a new press
ck_up:
    lda #0
    sta cheat_prev,y
ck_no:
    lda #0                   ; Z set
    rts

check_cheats:
    lda demo_flag
    bne cc_rts
    lda game_state
    cmp #GS_PLAYING
    bne cc_rts
    lda #$7F                 ; 1: column 7, row bit 0
    ldx #$01
    ldy #0
    jsr cheat_key
    beq cc_2
    jsr advance_to_next_wave
cc_2:
    lda #$7F                 ; 2: column 7, row bit 3
    ldx #$08
    ldy #1
    jsr cheat_key
    beq cc_3
    lda lives_count
    cmp #6
    bcs cc_3
    inc lives_count
    jsr draw_lives_icons
cc_3:
    lda #$FD                 ; 3: column 1, row bit 0
    ldx #$01
    ldy #2
    jsr cheat_key
    beq cc_4
    lda cheat_god
    eor #1
    sta cheat_god
    beq cc_god_off
    lda #2
    .byte $2C                ; (bit: skips the lda #0)
cc_god_off:
    lda #0
    sta $D020
cc_4:
    lda #$FD                 ; 4: column 1, row bit 3
    ldx #$08
    ldy #3
    jsr cheat_key
    beq cc_rts
    lda score_digits+3
    cmp #9
    bcs cc_rts
    inc score_digits+3
    jsr score_rebuild
    jsr redraw_score
cc_rts:
    rts
.endif

; check_sound_key: ROUT1.asm's sound_on_off: S switches the sound on and off. The letter in the corner of the screen shows
; the state (S or Q). A key counts once per press. (The original's K, keyboard or joystick, is gone: both are read.)
check_sound_key:
    lda #0
    sta cks_changed
cks_s:
    lda #$FD                 ; column 1: S is row bit 5
    sta $DC00
    lda $DC01
    and #$20
    bne cks_s_up
    lda ks_prev_s
    bne cks_done
    lda #1
    sta ks_prev_s
    jsr sound_toggle
    inc cks_changed
    jmp cks_done
cks_s_up:
    lda #0
    sta ks_prev_s
cks_done:
    lda cks_changed
    beq cks_rts
    lda #28                  ; S
    ldx sound_off
    beq cks_s_glyph
    lda #26                  ; Q
cks_s_glyph:
    sta str_s
    ldx #15                  ; the old letter out (columns 37-38 of the bottom row), the new one in, and the lives
    lda #0                   ; icons over the edge of the last one
cks_clear:
    sta $6000+(24*40+37)*8,x
    dex
    bpl cks_clear
    jsr draw_sound_indicator
    jsr draw_lives_icons
cks_rts:
    rts
cks_changed:
 .byte 0

ship_col:
 .byte 0
ship_row:
 .byte 0
ship_move_count:
 .byte 0

; --- Bullets: decoded from the real BBC data, not invented. BOMBS1.asm's
; move_bomb plots bombgra (EQUB 21,21,21,21,21,21,51,1 - one BBC byte-
; column, 8 scanlines) straight into (screen),Y for Y=7..0, i.e. Y IS the
; scanline offset with no inversion trick (unlike the ship's dual-buffer
; sprite routine, which is what made the ship need flipping) - so this
; decodes directly in top-to-bottom order. BBC MODE 2 colors, decoded
; carefully via the bit formula this time (pixel0=bits7,5,3,1; pixel1=
; bits6,4,2,0) rather than by hand - an earlier pass had this wrong for
; the x6 row (called it yellow+magenta; it's actually black+white,
; which is exactly the "extra yellow shadow" you flagged - that pixel
; should never have been drawn at all): 21($15)=black+white (x6 rows),
; 51($33)=magenta+magenta, 1($01)=black+red.
; BOMBS1.asm also plots one extra lone pixel in the NEXT column over
; (value 34/$22 at Y=14, i.e. that column's row 6, decoding to a lone
; magenta dot with black beside it) - that's the 3rd BBC pixel-pair of
; row 6, landing in this same C64 cell's other half (position 2 of the
; 4 color-pixels a cell holds), so it's included below, not dropped.
;
; 2 BBC pixels wide on its own (rows 0-5 and row 7), row 6 alone reaching
; 3 pixels wide via that extra dot. White isn't one of the 3 available
; colors here (yellow/cyan/magenta), so it's substituted with magenta -
; the only color reduction, not a shape change: the x6 rows' first
; pixel is real background (black), not a substituted color, so it's
; just left as background, no pixel drawn there at all.
;
; Pool size matches CONST.asm's mymaxbull (3), not an arbitrary "a few" -
; that's the real BBC cap on simultaneous player bullets. Movement is a
; full cell-row per tick (matching BOMBS1.asm's own "SBC #8" - it moves
; 8 BBC scanlines, i.e. one row, per game frame too), which is simple:
; no sub-cell/cell-boundary bookkeeping needed at all, just a plain row
; counter and compute_bullet_addr's row*40+col*8 math.
BULLET_COUNT = 3

bullet_bitmap:
 .byte $30,$30,$30,$30,$30,$30,$fc,$20

bullet_active:
 .res BULLET_COUNT
bullet_row:
 .res BULLET_COUNT
bullet_col:
 .res BULLET_COUNT
; game_paused/pause_key_prev: P-toggles-freeze debug feature (see
; game_loop) for taking clean screenshots - not a real BBC feature.
game_paused:
 .byte 0
pause_key_prev:
 .byte 0

; compute_bullet_addr: X = bullet slot index. Sets temp3 (word) = bitmap
; address of cell (bullet_row[X], bullet_col[X]) - bitmap only, bullets
; need no screen-matrix/color-RAM address (see above).
compute_bullet_addr:
    lda bullet_row,x
    ldy bullet_col,x
    jmp cell_addr

; cell_addr: A = cell row, Y = cell column -> temp3 = bitmap address of that cell ($6000 + row*320 + col*8), by table
; (the row*40 sum it replaces was a loop of up to 24 additions for every bullet drawn or erased). Clobbers A, Y, length.
cell_addr:
    sty length
    tay
    lda cell_row_lo,y
    sta temp3
    lda cell_row_hi,y
    sta temp3+1
    ldy length
    lda temp3
    clc
    adc cell_col_lo,y
    sta temp3
    lda temp3+1
    adc cell_col_hi,y
    sta temp3+1
    rts
cell_row_lo:
 .repeat 32, r
 .byte <($6000 + r * 320)
 .endrepeat
cell_row_hi:
 .repeat 32, r
 .byte >($6000 + r * 320)
 .endrepeat
cell_col_lo:
 .repeat 40, c
 .byte <(c * 8)
 .endrepeat
cell_col_hi:
 .repeat 40, c
 .byte >(c * 8)
 .endrepeat

; draw_bullet_x: X = bullet slot index. XOR-plots bullet_bitmap at that
; slot's current cell - also serves as its own erase (calling it twice
; at the same position cancels out), same as movestars/move_ship.
; Preserves X.
draw_bullet_x:
    jsr compute_bullet_addr
draw_bullet_t3:              ; (temp3 already points at the cell)
    ldy #0                   ; (unrolled: the shape is bullet_bitmap)
    lda #$30
    eor (temp3),y
    sta (temp3),y
    iny
    lda #$30
    eor (temp3),y
    sta (temp3),y
    iny
    lda #$30
    eor (temp3),y
    sta (temp3),y
    iny
    lda #$30
    eor (temp3),y
    sta (temp3),y
    iny
    lda #$30
    eor (temp3),y
    sta (temp3),y
    iny
    lda #$30
    eor (temp3),y
    sta (temp3),y
    iny
    lda #$FC
    eor (temp3),y
    sta (temp3),y
    iny
    lda #$20
    eor (temp3),y
    sta (temp3),y
    rts

; fire_bullet_if_requested: BOMBS1.asm's process_my_bombs, the fire half. Holding RETURN auto-repeats: while it is
; down and fire_delay (the BBC's bombdel) has run out, spawn_player_bullet fires and sets the delay to
; FIRE_DELAY passes of the game loop; the delay counts down once per pass, and releasing the key clears it so
; a fresh press fires at once. A full bullet pool leaves the delay alone, as in the original. During the demo
; demo_process_fire calls spawn_player_bullet directly on its own timer.
FIRE_DELAY = 7                   ; "LDA#7:STAbombdel" (the original's comment: "WAS 3!")
fire_delay:
 .byte 0

fire_bullet_if_requested:
    lda fire_delay
    beq fbr_read
    dec fire_delay
fbr_read:
    lda #$FE               ; clear bit0: select column 0 (RETURN's column)
    sta $DC00
    lda $DC01
    and #$02                 ; row bit 1 = RETURN
    beq fbr_held
    jsr read_joystick
    and #$10                 ; or the joystick's fire button (0 = pressed)
fbr_test:
    beq fbr_held
    lda #0
    sta fire_delay           ; released: the next press fires at once
    rts
fbr_held:
    lda fire_delay
    bne fbr_done
    jmp spawn_player_bullet  ; sets fire_delay if a slot was free
fbr_done:
    rts

; spawn_player_bullet: finds the first free slot in the player bullet
; pool and fires into it, or does nothing if the pool's full. Preserves
; nothing in particular - callers don't rely on any register after.
spawn_player_bullet:
    ldx #0
spb_find_slot:
    lda bullet_active,x
    beq spb_spawn
    inx
    cpx #BULLET_COUNT
    bne spb_find_slot
    rts                      ; pool is full - drop this shot
spb_spawn:
    lda #1
    sta bullet_active,x
    ; Spawn one row ABOVE the ship, never in the ship's own cell: that
    ; cell has the ship's own screen-matrix/color-RAM override (see
    ; SHIP_MATRIX_BYTE), so a bullet XOR'd in there shows the wrong
    ; colors, and worse, erase_ship/draw_ship overwrite it outright
    ; (not XOR) whenever the ship moves, desyncing the bullet's XOR
    ; parity permanently - this was the "stuck single pixel" bug.
    lda ship_row
    beq spb_row_zero
    sec
    sbc #1
    jmp spb_row_set
spb_row_zero:
    lda #0
spb_row_set:
    sta bullet_row,x
    lda ship_col
    clc
    adc #1                   ; middle of the ship's 3 cells
    sta bullet_col,x
    jsr draw_bullet_x
    lda #FIRE_DELAY
    sta fire_delay
    lda #SFX_FIRE
    jsr sfx_play
    rts

; move_bullets: advances every active bullet one cell-row up per call,
; deactivating instead of wrapping once it passes row 0 (compare
; movestars, which respawns - bullets just vanish off the top). BBC
; moves bullets a full row EVERY frame, untouched - but running this
; port at that real 1x rate (alongside the alien/alien-bullet throttles
; below also going to 1x) turned out too fast, not too slow, once
; combined - a deliberate 2x throttle kept in reserve here (not a
; guess at a "correct" value, just a speed budget) so there's still
; room to slow back down as more real complexity (remaining alien
; sprites, sound effects, more wave variety) lands and changes the
; overall pace again.
BULLET_MOVE_SLOWDOWN = 1         ; BOMBS1.asm moves a bullet 8 lines every pass; at 2 the bullets were 2.3x too slow
                                 ; against the original's alien rate (see alien_move_tick) to clear a wave
bullet_move_count:
 .byte 0

; IF_PROT_ROW target: A = a row, just loaded (Z set for row 0). Branches to target if the row is protected - the same
; rows STARS.asm's is_row_protected reports (0, 23, 24 and the text rows t_row), without the call.
.macro IF_PROT_ROW target
    beq target
    cmp #23
    beq target
    cmp #24
    beq target
    cmp t_row
    beq target
    cmp t_row+1
    beq target
.endmacro

move_bullets:
    inc bullet_move_count
    lda bullet_move_count
    cmp #BULLET_MOVE_SLOWDOWN
    bcc mbs_rts
    lda #0
    sta bullet_move_count

    ldx #0
mbs_loop:
    lda bullet_active,x
    beq mbs_next

    ; A bullet flies from the ship all the way to row 0 on every single
    ; shot, so it genuinely has to cross row 0 (the score bar) - it's
    ; XOR-drawn, and print_bitmap_line's text there is ORA-only/never
    ; erased, so a bullet whose XOR toggle lands mid-transit at the exact
    ; frame a score redraw happens can bake a wrong bit in permanently.
    ; Fix: just don't XOR-draw a bullet while it's on a protected row -
    ; one invisible frame passing through is a fair trade for never
    ; touching that memory at all. is_row_protected is STARS.asm's same
    ; row-0/23/24 check already used for stars - reused here rather than duplicated.
    ; (The protected-row test is is_row_protected's, inline: IF_PROT_ROW. The cell address is worked out once; the
    ; next cell up is 320 bytes before it.)
    jsr compute_bullet_addr
    lda bullet_row,x
    IF_PROT_ROW mbs_erase_skip
    jsr draw_bullet_t3        ; erase at the current position
mbs_erase_skip:
    lda bullet_row,x
    beq mbs_deactivate
    dec bullet_row,x

    lda bullet_row,x
    IF_PROT_ROW mbs_next
    lda temp3
    sec
    sbc #<320
    sta temp3
    lda temp3+1
    sbc #>320
    sta temp3+1
    jsr draw_bullet_t3        ; redraw at the new position
    jmp mbs_next
mbs_deactivate:
    lda #0
    sta bullet_active,x
mbs_next:
    inx
    cpx #BULLET_COUNT
    bne mbs_loop
mbs_rts:
    rts

; --- Alien bullets: a second, separate pool (6 slots, matching
; src/CONST.asm's real almaxbull), mirroring the player pool above but
; moving down instead of up. Spawned by alien_fire_bomb (DAT_DROPBOMB in
; the pattern interpreter below).
;
; alien_bullet_bitmap: real data now, decoded from BOMBS2.asm's
; .albomb (10 bytes: 8,12,20,20,20,20,20,20,8,8). The "non-cell-aligned,
; spills into the next cell down" premise this was previously blocked
; on turned out to be wrong when actually re-checked against the real
; code: init_bomb's spawn-Y computation does "ADC#8:AND#&F8", which
; unconditionally zeroes the low 3 bits, and every subsequent move adds
; 8 to an already-multiple-of-8 value - so the real sub_row xycalc2
; receives is always 0 in practice, never anything else. Bytes 0-7
; exactly fill one 8-scanline cell (green cap, 6 identical cyan stem
; rows); only the last 2 bytes (also green) ever spill, and they land
; in the TOP of the NEXT COLUMN OVER (xycalc2's X*8 addressing - a
; column step, not a row step), not a row below - a real, harmless,
; barely-visible artifact of the original's byte-oriented blit, not
; something worth new engine support for. Compressed to 8 rows here by
; dropping 2 of the 6 pixel-identical cyan stem rows (rows 2-7 all
; decode to the exact same "black,cyan" byte - dropping any 2 of them
; is visually lossless, just a marginally shorter stem), keeping the
; real cap-stem-cap silhouette in the existing single-cell convention.
; Real colors are green (cap) and cyan (stem) - cyan is already one of
; this shared XOR palette's 3 colors (yellow/cyan/magenta, see
; clear_screen), so only green needs substituting; mapped to yellow
; (not magenta, so alien bullets read as visually distinct from the
; player's white-substituted-to-magenta ones) - the same kind of single
; color-reduction the player bullet already needed, not a shape change.
ALIEN_BULLET_COUNT = 6

alien_bullet_bitmap:
 .byte $40,$50,$20,$20,$20,$20,$40,$50

alien_bullet_active:
 .res ALIEN_BULLET_COUNT
alien_bullet_row:
 .res ALIEN_BULLET_COUNT
alien_bullet_col:
 .res ALIEN_BULLET_COUNT
alien_bullet_fast:
 .res ALIEN_BULLET_COUNT

; alien_bullet_home: X = bomb slot (preserved). BOMBS2.asm's malbomb4: from wave 13 on, in a wave of fewer than 20
; aliens, bombs drift toward the ship - every bomb from wave 29, from wave 13 on only the slow ones. The original
; moves one pixel on half of its moves; a column here is 4 pixels, so one column on one move in eight.
alien_bullet_home:
    lda alien_pool_max_m1
    cmp #20
    bcs abh_rts
    lda c64_curwave
    cmp #13
    bcc abh_rts
    cmp #29
    bcs abh_go
    lda alien_bullet_fast,x
    bmi abh_rts
abh_go:
    stx afb_saved_x
    jsr demo_rand
    ldx afb_saved_x
    and #7
    bne abh_rts
    lda ship_col
    clc
    adc #1
    cmp alien_bullet_col,x
    beq abh_rts
    bcc abh_left
    inc alien_bullet_col,x
    rts
abh_left:
    dec alien_bullet_col,x
abh_rts:
    rts

; random_alien_bomb: once a pass, BOMBS2.asm's process_aliens_bombs - one pass in 16 a random alien of the pool
; drops a bomb (the patterns' own DAT_DROPBOMB are in addition).
random_alien_bomb:
    lda alien_bullet_live_count
    cmp #ALIEN_BULLET_COUNT
    bcs rab_rts
    jsr demo_rand
    and #15
    bne rab_rts
    jsr demo_rand
    and #63
    cmp alien_pool_max
    bcs rab_rts
    tax
    lda alien_active,x
    beq rab_rts
    lda alien_exploding,x
    bne rab_rts
    jmp alien_fire_bomb
rab_rts:
    rts

; compute_alien_bullet_addr: X = alien-bullet slot index. Same row*40+
; col*8 math as compute_bullet_addr, kept as its own copy rather than
; parameterized - 6502 has no cheap way to pass "which array" into a
; shared routine without self-modifying code, same tradeoff already
; noted for draw_score_bar/draw_body_text's table loops.
compute_alien_bullet_addr:
    lda alien_bullet_row,x
    ldy alien_bullet_col,x
    jmp cell_addr

; draw_alien_bullet_x: X = alien-bullet slot index. XOR-plots the
; placeholder shape at that slot's current cell - also its own erase,
; same as draw_bullet_x. Preserves X.
draw_alien_bullet_x:
    jsr compute_alien_bullet_addr
    ldy #0                   ; (unrolled: the shape is alien_bullet_bitmap)
    lda #$40
    eor (temp3),y
    sta (temp3),y
    iny
    lda #$50
    eor (temp3),y
    sta (temp3),y
    iny
    lda #$20
    eor (temp3),y
    sta (temp3),y
    iny
    lda #$20
    eor (temp3),y
    sta (temp3),y
    iny
    lda #$20
    eor (temp3),y
    sta (temp3),y
    iny
    lda #$20
    eor (temp3),y
    sta (temp3),y
    iny
    lda #$40
    eor (temp3),y
    sta (temp3),y
    iny
    lda #$50
    eor (temp3),y
    sta (temp3),y
    rts

; move_alien_bullets: mirrors move_bullets, downward - advances every
; active alien bullet one cell-row per call, deactivating past row 24
; (the last row) instead of wrapping. Same reserved 2x throttle as
; BULLET_MOVE_SLOWDOWN, same reasoning - see its comment.
alien_bullet_move_count:
 .byte 0

; BOMBS2.asm: a "fast" bomb moves every pass, the others every other pass (alien_bullet_fast, bit 7, chosen when it
; is dropped); the later waves' bombs also drift toward the ship (alien_bullet_home).
move_alien_bullets:
    inc alien_bullet_move_count

    ldx #0
mabs_loop:
    lda alien_bullet_active,x
    beq mabs_next
    lda alien_bullet_fast,x
    bmi mabs_move
    lda alien_bullet_move_count
    and #1
    bne mabs_next
mabs_move:

    ; Same reasoning as move_bullets above - an alien bullet reaching
    ; row 23/24 on its way to deactivating at the bottom would XOR
    ; straight through the flags/lives icons (own-palette overwrite
    ; objects, same corruption risk as the score bar text).
    lda alien_bullet_row,x
    IF_PROT_ROW mabs_erase_skip
    jsr draw_alien_bullet_x    ; erase at the current position
mabs_erase_skip:
    lda alien_bullet_row,x
    cmp #24
    beq mabs_deactivate
    inc alien_bullet_row,x
    jsr alien_bullet_home

    lda alien_bullet_row,x
    IF_PROT_ROW mabs_next
    jsr draw_alien_bullet_x    ; redraw at the new position
    jmp mabs_next
mabs_deactivate:
    lda #0
    sta alien_bullet_active,x
    dec alien_bullet_live_count
mabs_next:
    inx
    cpx #ALIEN_BULLET_COUNT
    bne mabs_loop
    rts

; --- The "burst" explosion - the REAL BBC explosion sequence (ALIENS3.asm's `.explosion`), decoded from O.GRAPHIC's
; graph-table entries 0-5 (row-reversed, 4-bit-nibble dual-buffer format) and pixel-verified against the alien
; shapes before use. The aliens' bursts are now sprite shapes (the same six frames, made from these tables by
; tools/make_sprtest.py); the ship's burst is still drawn here, into the bitmap, as a plain overwrite of each frame.
; Each frame keeps its own 2-colour palette (all six are fire colours: yellow/red/white).
;
; draw_explosion_here: temp3/temp4/temp2 already point at the target cell (compute_ship_addrs). explosion_frame_num
; (0-5) selects the frame, advanced once per tick by ship_explode_tick. Doesn't touch X, only Y.
explosion_frame_num:
 .byte 0
explosion_matrix_cur:
 .byte 0
explosion_colorram_cur:
 .byte 0

explosion_frame_lo:
 .byte <explosion_frame_0,<explosion_frame_1,<explosion_frame_2
 .byte <explosion_frame_3,<explosion_frame_4,<explosion_frame_5
explosion_frame_hi:
 .byte >explosion_frame_0,>explosion_frame_1,>explosion_frame_2
 .byte >explosion_frame_3,>explosion_frame_4,>explosion_frame_5
explosion_matrix_tab:
 .byte $71,$72,$71,$72,$72,$72
explosion_colorram_tab:
 .byte $02,$01,$02,$01,$01,$01

explosion_frame_0:                  ; hi=yellow(7) lo=white(1) colorram=red(2)
 .byte $00,$00,$00,$00,$00,$00,$00,$00
 .byte $00,$00,$00,$00,$40,$71,$65,$42
 .byte $00,$00,$00,$00,$00,$00,$00,$00
 .byte $0d,$00,$00,$00,$00,$00,$00,$00
 .byte $81,$59,$14,$10,$00,$00,$00,$00
 .byte $40,$70,$00,$00,$00,$00,$00,$00

explosion_frame_1:                  ; hi=yellow(7) lo=red(2) colorram=white(1)
 .byte $00,$00,$00,$00,$00,$00,$00,$05
 .byte $00,$00,$80,$42,$51,$55,$4c,$40
 .byte $00,$00,$00,$00,$00,$00,$40,$c0
 .byte $25,$01,$00,$00,$00,$00,$00,$00
 .byte $00,$c3,$85,$54,$10,$20,$00,$00
 .byte $60,$54,$00,$00,$00,$00,$00,$00

explosion_frame_2:                  ; hi=yellow(7) lo=white(1) colorram=red(2)
 .byte $03,$01,$01,$01,$01,$01,$06,$d4
 .byte $00,$41,$41,$51,$15,$08,$00,$28
 .byte $00,$00,$c0,$40,$40,$40,$40,$50
 .byte $54,$05,$01,$00,$00,$00,$00,$00
 .byte $88,$00,$81,$49,$44,$54,$14,$30
 .byte $14,$97,$50,$00,$00,$00,$00,$00

explosion_frame_3:                  ; hi=yellow(7) lo=red(2) colorram=white(1)
 .byte $02,$01,$01,$01,$01,$01,$04,$90
 .byte $41,$41,$11,$04,$00,$10,$10,$34
 .byte $00,$80,$40,$40,$40,$40,$40,$20
 .byte $40,$14,$02,$00,$00,$00,$00,$00
 .byte $cd,$30,$00,$41,$44,$44,$14,$20
 .byte $04,$01,$58,$00,$00,$00,$00,$00

explosion_frame_4:                  ; hi=yellow(7) lo=red(2) colorram=white(1)
                                      ; (red/white tied 4px each - the
                                      ; one genuine judgment call across
                                      ; all 6 frames, kept consistent
                                      ; with frames 1/3/5)
 .byte $02,$00,$00,$04,$00,$01,$00,$43
 .byte $00,$00,$04,$40,$41,$34,$00,$00
 .byte $40,$00,$00,$20,$40,$40,$00,$41
 .byte $84,$00,$04,$00,$00,$00,$00,$00
 .byte $00,$4d,$10,$04,$04,$40,$02,$00
 .byte $d0,$00,$00,$10,$00,$00,$00,$00

explosion_frame_5:                  ; hi=yellow(7) lo=red(2) colorram=white(1)
                                      ; (colorram slot unused this frame
                                      ; - 0 pixels use it - kept for
                                      ; table consistency)
 .byte $08,$06,$00,$04,$00,$00,$00,$90
 .byte $00,$00,$41,$00,$00,$00,$00,$00
 .byte $00,$60,$20,$00,$40,$00,$00,$00
 .byte $80,$04,$00,$00,$00,$00,$00,$00
 .byte $00,$00,$00,$01,$40,$84,$00,$20
 .byte $04,$02,$08,$00,$00,$00,$00,$00

draw_explosion_here:
    ldy explosion_frame_num
    lda explosion_frame_lo,y
    sta screen
    lda explosion_frame_hi,y
    sta screen+1
    lda explosion_matrix_tab,y
    sta explosion_matrix_cur
    lda explosion_colorram_tab,y
    sta explosion_colorram_cur

    lda temp3
    sta sce_range_lo
    lda temp3+1
    sta sce_range_hi
    lda #24
    sta sce_range_len
    jsr star_evict_range
    ldy #0
deh_top:
    lda (screen),y
    sta (temp3),y
    iny
    cpy #24
    bne deh_top
    lda screen
    clc
    adc #24
    sta screen
    lda screen+1
    adc #0
    sta screen+1
    lda temp3
    clc
    adc #<320
    sta temp3
    lda temp3+1
    adc #>320
    sta temp3+1
    lda temp3
    sta sce_range_lo
    lda temp3+1
    sta sce_range_hi
    lda #24
    sta sce_range_len
    jsr star_evict_range
    ldy #0
deh_bottom:
    lda (screen),y
    sta (temp3),y
    iny
    cpy #24
    bne deh_bottom
    lda explosion_matrix_cur
    ldy #0
    sta (temp4),y
    ldy #1
    sta (temp4),y
    ldy #2
    sta (temp4),y
    ldy #40
    sta (temp4),y
    ldy #41
    sta (temp4),y
    ldy #42
    sta (temp4),y
    lda explosion_colorram_cur
    ldy #0
    sta (temp2),y
    ldy #1
    sta (temp2),y
    ldy #2
    sta (temp2),y
    ldy #40
    sta (temp2),y
    ldy #41
    sta (temp2),y
    ldy #42
    sta (temp2),y
    rts

; ALIEN_COUNT=33: sized for the real game's largest per-wave pool, not a
; typical one - see wave_pool_size/alien_pool_max below. Real waves
; normally use 7-10 concurrent aliens; group 45 (reachable in waves
; 3/7/11/15's real group lists) temporarily expands the pool to 33 for
; a boss-like swarm (src/ALIENS1.asm's alien2: "CMP#45:BNEspecial:
; LDX#33:STXaliens"). The array size has to cover the max any wave can
; reach; alien_pool_max/alien_pool_max_m1 (set per-wave, and bumped
; again on group 45) is what actually bounds how many of these slots a
; given wave's spawn/move/collision loops use - see try_load_next_group
; and init_alien_wave.
ALIEN_COUNT = 33
MAXPATT = 4                ; real CONST.asm value - concurrent spawn-group
                            ; slots. NOT "4 groups from different wave-list
                            ; entries at once" (see try_load_next_group's
                            ; header) - just large enough for one entry's
                            ; sub-records (patt45 needs 3, the largest).

; wave_pool_size: real WAVE.asm's own per-wave first EQUB byte (pool
; size), waves 0-15 in order - matches wave_group_list's own indexing
; (c64_curwave AND 15). Read once per wave in init_alien_wave into
; alien_pool_max/alien_pool_max_m1 (real aliens/aliensm1) - the dynamic
; bound the spawn/move/collision loops below actually use, NOT
; ALIEN_COUNT itself (which just has to be big enough for the largest
; case - see its own comment above).
wave_pool_size:
 .byte 10,8,10,8,10,10,8,8,10,7,8,10,10,8,8,8

alien_pool_max:
 .byte 0
alien_pool_max_m1:
 .byte 0

alien_active:
 .res ALIEN_COUNT
alien_type:
 .res ALIEN_COUNT
; alien_disp_col/row: the cell position currently RENDERED - separate
; from alien_x/alien_y (below), which track the alien's real BBC-scale
; position (color-pixel column, scanline). Redraw only happens when the
; derived cell (x/4, y/8) actually changes - see alien_refresh_display.
alien_disp_col:
 .res ALIEN_COUNT
alien_disp_row:
 .res ALIEN_COUNT
alien_x:
 .res ALIEN_COUNT
alien_y:
 .res ALIEN_COUNT
; Per-alien pattern-interpreter state - see alien_exec_instr.
alien_pat_lo:
 .res ALIEN_COUNT
alien_pat_hi:
 .res ALIEN_COUNT
alien_pat_off:
 .res ALIEN_COUNT
alien_pat_reflect:
 .res ALIEN_COUNT
alien_direct:
 .res ALIEN_COUNT
alien_mult:
 .res ALIEN_COUNT
alien_loop_count:
 .res ALIEN_COUNT
alien_loop_start:
 .res ALIEN_COUNT

; --- Collision/death bookkeeping. alien_hp_table/alien_score_table are
; the REAL ROUT2.asm alien_hits / ROUT3.asm alien_score tables, both
; indexed 0-11 by the same (gra-12)/2 formula alien_type already uses
; (traced from ALIENS2.asm's own "SEC:SBC#12:LSRA" indexing code, not
; guessed) - 12 real entries now that all 12 real alien types are
; reachable, not the old 3-entry simplification (which was also a real
; latent bug: alien_score_table,X with X=alien_type read past the end
; of a 3-byte table for any type >= 3, into whatever memory followed).
alien_hp_table:
 .byte 1, 1, 1, 1, 1, 10, 2, 5, 5, 2, 2, 2
alien_score_table:
 .byte 2, 2, 2, 2, 4, 8, 4, 4, 6, 8, 8, 8   ; source's alien_score units (x10 = real points)

alien_hp:
 .res ALIEN_COUNT
alien_exploding:
 .res ALIEN_COUNT
alien_explode_timer:
 .res ALIEN_COUNT
EXPLOSION_FRAME_COUNT = 6   ; explosion_frame_0..5 - see draw_explosion_here

; init_alien_hp: X = alien slot (alien_type,X already set). Sets
; alien_hp,X from alien_hp_table and clears alien_exploding,X - shared
; by pas_spawn and asc_spawn, both of which need identical fresh-spawn
; bookkeeping. Preserves X and Y (callers keep indexes in both).
init_alien_hp:
    tya                      ; preserve Y: pas_spawn keeps its spawn-table offset in it and asc_spawn the
    pha                      ; parent's slot (both used Y after this call, and got the alien's type instead -
    lda #0                   ; wrong flight pattern for every spawned alien, a garbage one for some, which
    sta alien_exploding,x    ; sent the pattern interpreter into an endless loop)
    ldy alien_type,x
    lda alien_hp_table,y
    sta alien_hp,x
    pla
    tay
    rts

; alien_explode_tick: X = alien slot, already known to be exploding. alien_explode_timer,X counts UP as a frame index
; (0..5) through the real 6-frame explosion sequence, which the sprite multiplexer shows (spr_build reads the
; timer); the slot is freed once all 6 frames have shown.
alien_explode_tick:
    lda alien_explode_timer,x
    cmp #EXPLOSION_FRAME_COUNT
    bcs aet_finish
    inc alien_explode_timer,x
    rts
aet_finish:
    lda #0
    sta alien_active,x
    sta alien_exploding,x
    dec alien_live_count
    rts

; sp_x ... sp_rely: ALL 46 real spawn groups (PATT.asm's patt0-patt45), flattened to 54 rows (6 groups have 2 sub-records,
; patt45 has 3 - see PATT.asm's own EQUB1/EQUB2/EQUB3 sub-record counts), every field exactly as PATT.asm has it (generated
; from it and compared with it by a script, 2026-11-19; an earlier version had x and y cut to cells, which moved a start by up
; to 3 pixels across and 7 lines down, and turned the "random x" starts 78 and 79 into 74):
;   x, y, type, delay, count, pattern, relx, rely
; One array per column (sp_x, sp_y, ...), each 54 long and indexed by the row number: a table of rows of 8 bytes needed
; row*8 as an offset, which does not fit a byte past row 31, so groups 28-45 (patt28 on: rows 32-53) read the wrong rows.
; x: the BBC's byte column 0-79 (2 pixels each, so the alien's x in colour pixels is 2 * x); 78 and 79 are not positions but "start
;    somewhere random" (see pas_spawn). y: the BBC scanline 0-255.
; type: (gra-12)/2 - the real ALIENS2.asm indexing formula (traced from its "SEC:SBC#12:LSRA" - see the collision/death
;    bookkeeping comment below), giving all 12 real alien types.
; delay/count: initdel/initnum as-is (spawn cadence, total spawns).
; pattern: initpnum as-is - bit7 = reflect (see alien_select_pattern), bits0-6 = which patdat block (0-29, pattern_table below).
; relx/rely: initrelx/initrely as-is (a byte; 232 is -24). After EVERY individual spawn from a group, ALIENS2.asm's proc5 walks
;    that group's OWN spawn point by (relx,rely) before the next alien in the group spawns - see alien_spawn_cur_x/y and pas_spawn.
sp_x:
 .byte 0,73,12,62,0,74,6,0,7,73,66,36,38,0,73,33,41,0
 .byte 74,0,74,0,74,48,27,0,74,2,72,6,69,0,74,0,74,73
 .byte 1,78,79,74,0,2,72,78,79,0,74,78,79,78,79,0,0,0
sp_y:
 .byte 50,50,24,24,255,255,40,231,231,231,231,32,32,32,32,32,32,130
 .byte 130,210,210,32,32,32,32,32,32,255,255,255,255,32,32,32,32,32
 .byte 32,32,32,32,32,32,32,32,32,32,32,32,32,32,32,40,72,96
sp_type:
 .byte 0,0,3,3,4,4,6,6,4,6,4,4,4,2,2,9,9,0
 .byte 0,3,3,1,1,2,2,4,4,4,4,2,2,3,3,4,4,10
 .byte 10,3,3,11,11,2,2,4,4,0,0,2,2,3,3,5,7,8
sp_delay:
 .byte 5,5,4,4,20,20,50,8,8,8,8,6,6,5,5,6,6,6
 .byte 6,5,5,7,7,5,5,5,5,3,3,3,3,4,4,2,2,4
 .byte 4,8,8,4,4,4,4,5,5,4,4,16,14,8,8,1,4,4
sp_count:
 .byte 20,20,30,30,2,2,4,10,10,10,10,15,15,8,8,12,12,16
 .byte 16,12,12,12,12,10,10,8,8,20,20,16,16,14,14,21,21,12
 .byte 12,20,20,14,14,18,18,12,12,19,19,20,20,20,20,1,16,15
sp_pattern:
 .byte 0,128,1,129,2,130,4,5,5,133,133,6,134,7,135,8,136,9
 .byte 137,10,138,11,139,13,141,14,142,15,143,16,144,17,145,18,146,19
 .byte 147,20,148,21,149,22,150,23,151,24,152,25,153,26,154,29,27,28
sp_relx:
 .byte 0,0,0,0,8,248,0,0,0,0,0,0,0,0,0,0,0,0
 .byte 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,3,253,0
 .byte 0,0,0,0,0,0,0,0,0,2,254,0,0,0,0,0,0,0
sp_rely:
 .byte 5,5,0,0,232,232,16,0,0,0,0,0,0,0,0,0,0,0
 .byte 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
 .byte 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0

; patt_group_row_start/row_count: patt-group-number (0-45, WAVE.asm's
; own numbering) -> which row(s) of alien_spawn_table above it expands
; to. Used by init_alien_wave to turn a wave's group-number list
; (wave_group_list below) into the actual flattened spawn rows.
patt_group_row_start:
 .byte 0,1,2,3,4,6,7,9,11,12,13,14,15,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31,32,33,34,35,36,37,38,39,40,41,42,43,44,45,46,47,49,51
patt_group_row_count:
 .byte 1,1,1,1,2,1,2,2,1,1,1,1,2,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,2,2,3

; wave_group_list: all 16 real waves (WAVE.asm's wave0-wave15), each an
; ordered list of patt-group numbers, straight from source - not
; reordered or reinterpreted. Fixed 8-byte stride (WAVE_GROUP_STRIDE;
; the largest real wave, wave15, uses exactly 8), padded with 255
; (WAVE_GROUP_END) past each wave's real count.
WAVE_GROUP_STRIDE = 8
WAVE_GROUP_END = 255
wave_group_list:
 .byte 0,2,43,1,11,10,255,255   ; wave0
 .byte 6,7,6,7,4,255,255,255   ; wave1
 .byte 5,8,9,13,14,255,255,255   ; wave2
 .byte 10,11,23,24,2,3,45,255   ; wave3
 .byte 16,17,18,15,5,27,255,255   ; wave4
 .byte 6,7,6,7,12,19,20,255   ; wave5
 .byte 10,11,10,11,2,3,255,255   ; wave6
 .byte 13,14,21,22,23,24,45,255   ; wave7
 .byte 4,4,0,1,5,17,18,255   ; wave8
 .byte 8,9,12,44,2,255,255,255   ; wave9
 .byte 25,26,15,16,29,255,255,255   ; wave10
 .byte 27,28,12,37,38,28,45,255   ; wave11
 .byte 29,30,8,9,31,32,255,255   ; wave12
 .byte 33,34,15,16,25,26,255,255   ; wave13
 .byte 23,24,35,36,21,22,255,255   ; wave14
 .byte 39,40,3,10,11,41,42,45   ; wave15

; --- Real per-wave spawn-group activation, ported directly from
; ALIENS1.asm's init_new_aliens/init_new_al2/alien2/alien4/alien5/
; alien6/normal_process and ALIENS2.asm's proc4/proc6/proc5 (the
; initact/almove/albullact-gated loader), replacing an earlier custom
; scheme that activated a whole wave's groups at once - which was the
; actual cause of a wave's aliens all appearing mixed together from the
; start instead of the real game's strictly sequential one-group-at-a-
; time reveal (confirmed against a screenshot: wave 1 should show only
; patt0/1's blue aliens at first, not patt2's magenta ones too).
pat_st:
 .res MAXPATT
alien_spawn_delay_left:
 .res MAXPATT
alien_spawn_count_left:
 .res MAXPATT
; alien_spawn_cur_x/y: each active slot's OWN current spawn point, in
; the same raw units as alien_x/alien_y - starts at its row's col*4/
; row*8 and walks by the row's relx/rely after every individual spawn
; (see pas_spawn) - NOT the same value as the static table column/row
; past the group's first spawn. This is what alien_disp_col/row above
; are really tracking for a freshly spawned alien (raw position / 4 or
; / 8), same convention as live aliens.
alien_spawn_cur_x:
 .res MAXPATT
alien_spawn_cur_y:
 .res MAXPATT
; alien_spawn_row: for each active slot, which alien_spawn_table row it
; was expanded from - process_alien_spawns/pas_spawn need this to
; re-read the row's type/pattern/relx/rely/delay-reload fields (only
; delay/count/cur_x/cur_y get copied out into their own per-slot arrays;
; everything else is re-read from the master table on demand).
alien_spawn_row:
 .res MAXPATT

; init_act/alien_live_count/alien_bullet_live_count: real ALIENS1/2/3.
; asm and BOMBS2.asm counters (initact/almove/albullact) - see
; try_load_next_group's header for the exact real increment/decrement
; sites these mirror, and where each is wired in this port.
init_act:
 .byte 0
alien_live_count:
 .byte 0
alien_bullet_live_count:
 .byte 0
; wave_base_off/wave_off: real ALIENS1.asm's wavbase/wavoff - wave_off
; indexes this wave's own slice of wave_group_list (wave_base_off is
; that slice's start, cached once per wave instead of recomputed from
; c64_curwave on every call).
wave_base_off:
 .byte 0
wave_off:
 .byte 0

; init_alien_wave: the one-time per-wave reset - clears the alien pool
; (erasing any still-drawn aliens first: the debug SPACE key can call
; this mid-wave with aliens still on screen, which would otherwise leave
; their bitmap/color cells stuck - "poor cleanup between waves"), the 3
; real counters, and pat_st, and points wave_off/wave_base_off at the
; start of this wave's group list. No longer expands any groups itself
; - try_load_next_group does that now, one real wave-list entry at a
; time, same as the real ALIENS1.asm.
init_alien_wave:
    ldx #0
iaw_clear:
    lda #0
    sta alien_active,x
    inx
    cpx #ALIEN_COUNT
    bne iaw_clear

    ldx #0
iaw_clear_slots:
    lda #0
    sta pat_st,x
    inx
    cpx #MAXPATT
    bne iaw_clear_slots

    lda #0
    sta init_act
    sta alien_live_count
    sta alien_bullet_live_count
    sta wave_off

    lda c64_curwave
    and #15
    tay
    lda wave_pool_size,y        ; real aliens/aliensm1 - see their own
    sta alien_pool_max            ; comment above wave_pool_size (group
    sec                           ; 45 bumps these again mid-wave, in
    sbc #1                        ; try_load_next_group)
    sta alien_pool_max_m1
    tya
    asl a
    asl a
    asl a
    sta wave_base_off           ; = wave_index * WAVE_GROUP_STRIDE
    rts

iaw_row_start:
 .byte 0
iaw_row_count:
 .byte 0
iaw_row:
 .byte 0
; try_load_next_group: real init_new_aliens/init_new_al2, called once
; per frame from game_loop (same cadence as the real main_loop's own
; "JSRinit_new_aliens"). Only loads the wave's NEXT group-list entry
; once init_act/alien_live_count/alien_bullet_live_count are ALL zero
; (real "LDAinitact:ORAalmove:ORAalbullact:BNEalien1") - every alien and
; bullet from the CURRENT group must be completely gone before the next
; group even starts spawning. This strict sequencing (not a bounded
; "N concurrent groups" scheme - MAXPATT=4 is just how many sub-records
; one wave-list entry can have, patt45's max) is what makes a wave's
; opening show only one alien type/color at a time, not several mixed
; together. Reaching the wave's WAVE_GROUP_END terminator here (real:
; the wave-list byte having bit7 set) advances to the next wave - there
; is no separate "check_wave_clear" in the real source, wave completion
; is just what this gate naturally does once the list is exhausted.
try_load_next_group:
    lda init_act
    ora alien_live_count
    ora alien_bullet_live_count
    beq tlng_gate_ok        ; routine's grown too big for a direct branch
    jmp tlng_done             ; to tlng_done, so invert-and-jump instead
tlng_gate_ok:

    ldx wave_off
    cpx #WAVE_GROUP_STRIDE
    bne tlng_wave_not_done   ; same reason - tlng_wave_done is now out
    jmp tlng_wave_done         ; of direct-branch range
tlng_wave_not_done:
    lda wave_base_off
    clc
    adc wave_off
    tax
    lda wave_group_list,x
    cmp #WAVE_GROUP_END
    beq tlng_wave_done
    tax

    ; Real ALIENS1.asm's alien2: group 45 temporarily expands the pool
    ; to 33 for the rest of this wave (see ALIEN_COUNT's own comment) -
    ; init_alien_wave will reset this back to the wave's own base size
    ; on the next wave transition.
    cpx #45
    bne tlng_not_special
    lda #33
    sta alien_pool_max
    lda #32
    sta alien_pool_max_m1
tlng_not_special:
    lda patt_group_row_start,x
    sta iaw_row_start
    lda patt_group_row_count,x
    sta iaw_row_count
    inc wave_off

    lda #0
    sta iaw_row
tlng_row_loop:
    lda iaw_row
    cmp iaw_row_count
    beq tlng_done

    ldx #0                    ; real alien5's free-slot scan
tlng_find_slot:
    lda pat_st,x
    beq tlng_slot_found
    inx
    cpx #MAXPATT
    bne tlng_find_slot
    rts                       ; no free slot - real behavior just stops
                               ; trying for this call, retried next frame
tlng_slot_found:
    lda iaw_row_start
    clc
    adc iaw_row
    sta alien_spawn_row,x
    tay                        ; Y = the row
    lda sp_delay,y
    sta alien_spawn_delay_left,x
    lda sp_count,y
    sta alien_spawn_count_left,x
    lda sp_x,y                   ; the group's walking spawn point: the BBC's initx (a byte column) and inity
    sta alien_spawn_cur_x,x
    lda sp_y,y
    sta alien_spawn_cur_y,x
    lda #1
    sta pat_st,x
    inc init_act

    inc iaw_row
    jmp tlng_row_loop
tlng_wave_done:
    jsr advance_to_next_wave
tlng_done:
    rts

iaw_row_to_offset:               ; A = master row index -> temp1 (kept as it was named: the row itself now, see sp_x)
    sta temp1
    rts

; process_alien_spawns: called once per cycle through the pool (alien_move_tick). For each OCCUPIED
; pat_st slot: counts its delay down, and on reaching 0, spawns one
; alien into the first free pool slot (dropping the spawn if the pool's
; full) and reloads the delay - real ALIENS2.asm's proc1/proc6/proc4/
; proc5. On the slot's count_left reaching 0 (all its real spawns
; done), frees pat_st and decrements init_act (real proc4's "DECinitnum,
; X:BNEproc5 / LDA#0:STAinitst,X:DECinitact") - this is what lets
; try_load_next_group's gate eventually open again.
pas_slot:
 .byte 0
pas_xs:
 .byte 0

process_alien_spawns:
    lda #0
    sta pas_slot
pas_loop:
    ldy pas_slot
    lda pat_st,y
    bne pas_active
    jmp pas_next
pas_active:
    lda alien_spawn_count_left,y
    bne pas_has_count
    jmp pas_next
pas_has_count:
    lda alien_spawn_delay_left,y   ; DEC has no absolute,Y mode - do it
    sec                             ; as a plain load/subtract/store
    sbc #1
    sta alien_spawn_delay_left,y
    beq pas_delay_done
    jmp pas_next                    ; out of branch range - see pas_next
                                      ; itself for the same pattern
pas_delay_done:

    lda alien_spawn_row,y           ; this active slot's master row
    jsr iaw_row_to_offset           ; temp1 = row
    ldx temp1
    lda sp_delay,x
    sta alien_spawn_delay_left,y
    lda alien_spawn_count_left,y   ; DEC has no absolute,Y mode
    sec
    sbc #1
    sta alien_spawn_count_left,y
    bne pas_spawn_one
    lda #0                          ; this slot's real spawns are all
    sta pat_st,y                    ; done - free it and let
    dec init_act                    ; try_load_next_group's gate see it
pas_spawn_one:

    ldx #0
pas_find_slot:
    lda alien_active,x
    beq pas_spawn
    inx
    cpx alien_pool_max         ; real ALIENS2.asm proc6's "LDYaliensm1"
    bne pas_find_slot           ; free-slot search bound
    jmp pas_next             ; pool full - drop this spawn
pas_spawn:
    lda #1
    sta alien_active,x
    inc alien_live_count

    ldy pas_slot
    lda alien_spawn_cur_x,y   ; this group's CURRENT walking spawn point (a byte column, 0-79)
    ; ALIENS2.asm's proc4: "JSRrand:AND#31 / CPX#78:BEQalter_start_x / CPX#79:BNEuse_original_x / ADC#40": a group at 78 starts
    ; anywhere in columns 0-31, one at 79 in columns 41-72 (the carry the two compares leave set makes it +41)
    cmp #78
    bcc pas_x_plain
    sta pas_xs
    jsr rand                   ; (touches only A)
    and #31
    ldy pas_xs
    cpy #79
    bcc pas_x_set              ; 78: columns 0-31
    clc
    adc #41                    ; 79: columns 41-72
pas_x_set:
    ldy pas_slot
pas_x_plain:
    asl a                      ; byte column -> colour pixels (2 each)
    sta alien_x,x
    lsr a
    lsr a
    sta alien_disp_col,x        ; rendered cell = raw x / 4
    lda alien_spawn_cur_y,y
    sta alien_y,x
    jsr y_to_row
    sta alien_disp_row,x        ; rendered cell = scaled real row

    ldy temp1                  ; back to the table's row for
    lda sp_type,y              ; the fields that don't walk (type/pattern)
    sta alien_type,x
    jsr init_alien_hp
    lda #0
    sta alien_mult,x         ; forces an immediate pattern-read on this
                              ; alien's first tick, not a move first
    lda sp_pattern,y
    jsr alien_select_pattern

    ; Walk this group's own spawn point by (relx,rely) for the NEXT
    ; spawn from this same record - real BBC (ALIENS2.asm's proc5) does
    ; this after every single spawn, unconditionally. Y was clobbered by
    ; alien_select_pattern above (it uses Y itself) - reload temp1, the
    ; table offset is still valid there. length is free scratch (no jsr
    ; between this and its use).
    ldy temp1
    lda sp_rely,y               ; rely
    sta length
    lda sp_relx,y               ; relx (a byte; the add drops its carry, as proc5's does)
    ldy pas_slot
    clc
    adc alien_spawn_cur_x,y
pas_wrap80:
    cmp #80                     ; chk_xinit_wrap
    bcc pas_wrapped
    sbc #80
    jmp pas_wrap80
pas_wrapped:
    sta alien_spawn_cur_x,y
    lda alien_spawn_cur_y,y
    clc
    adc length
    sta alien_spawn_cur_y,y

pas_next:
    inc pas_slot
    lda pas_slot
    cmp #MAXPATT
    beq pas_done
    jmp pas_loop
pas_done:
    rts

; c64_curwave: advances once try_load_next_group's gate opens with the
; wave's group list exhausted (its own real WAVE_GROUP_END check, no
; separate "check_wave_clear" needed - see that routine's header).
; c64_curwave itself increments unboundedly, matching ALIENS1.asm's own
; "INCcurwave" - the wraparound (mod 16) only happens where it's used
; to index wave_group_list, in init_alien_wave, matching the real
; source's own "AND#15" at that same point. level_ones (the displayed
; level number) tracks it 1:1, uncapped now that draw_level_flags does
; the real x10/x5/x1 tally instead of one icon per level.
c64_curwave:
 .byte 0

; advance_to_next_wave: the actual wave-advance body (c64_curwave++,
; Zone tune, flag-count update, reset for the new wave) - called by
; try_load_next_group.
advance_to_next_wave:
    inc c64_curwave
    lda demo_flag                ; ALIENS1.asm: the between-levels tune, or the zone tune every 16th wave
    bne anw_no_tune
    lda c64_curwave
    and #15
    bne anw_between
    lda #MUS_ZONE
    bne anw_tune
anw_between:
    lda #MUS_BETWEEN
anw_tune:
    jsr music_start
anw_no_tune:
    inc level_ones
    jsr draw_level_flags
    jsr init_alien_wave
    lda #0
    sta sixteen_flag             ; ALIENS1.asm: "LDA#0:STAsixteen_flag" after the flags
    jmp show_zone_message        ; ALIENS1.asm's init_snd: "ENTERING ZONE n"

; --- Alien flight patterns: a real interpreter for ALIENS3.asm/
; ALIENS4.asm's pattern bytecode (an earlier pass used simple placeholder
; drift instead, before this was traced end to end against the source):
;
; Each pattern (c64_patdat0-29, PATDAT.asm) is a byte stream read one
; instruction at a time (alien_pat_off). A byte with bit7 SET is a
; (magnitude, direction) pair: AND $7F is how many ticks to keep moving
; in the SAME direction (alien_mult) before reading another instruction,
; and the next byte is the direction - an index into the 56-entry
; addrelx_tab/addrely_tab compass (8 directions x 6 speeds, plus 2
; special high-arc rows; see ROUT1.asm's addrelx/addrely, xstep=1/
; ystep=4). A byte with bit7 CLEAR is a command, dispatched through
; ALIENS4.asm's actiontab: values are already *2 (byte offsets into a
; table of 2-byte pointers, same convention as the graph/initgra table
; - see the alien graphics note above), which is why DAT_LOOP etc. below
; are even numbers, not 0-7.
;
; Reflection (alien_pat_reflect, from the spawn table's pattern-selector
; bit7 - see alien_select_pattern): mirrors the direction horizontally.
; ALIENS3.asm's flip_table is stored pre-XORed with 7 because the code
; unconditionally EORs its result by 7 again afterward; flip_table_net
; below is the two XORs already cancelled out, so it's used directly -
; EXCEPT the "acute angle" case (direction >= 48, the special rows,
; skipped past the table entirely) still needs a real "EOR #7", which
; is not cancelled by anything - see aei_direction.
DAT_LOOP     = 0
DAT_NEWPAT   = 2
DAT_NEWALIEN = 4
DAT_DIE      = 6
DAT_DROPBOMB = 8
DAT_FOR_LOOP = 10
DAT_NEXT     = 12
DAT_MVE      = 14

addrelx_tab:
 .byte $00,$02,$00,$fe,$02,$02,$fe,$fe
 .byte $00,$04,$00,$fc,$04,$04,$fc,$fc
 .byte $00,$06,$00,$fa,$06,$06,$fa,$fa
 .byte $00,$08,$00,$f8,$08,$08,$f8,$f8
 .byte $00,$0a,$00,$f6,$0a,$0a,$f6,$f6
 .byte $00,$0c,$00,$f4,$0c,$0c,$f4,$f4
 .byte $04,$04,$fc,$fc,$04,$04,$fc,$fc
addrely_tab:
 .byte $fc,$00,$04,$00,$fc,$04,$04,$fc
 .byte $f8,$00,$08,$00,$f8,$08,$08,$f8
 .byte $f4,$00,$0c,$00,$f4,$0c,$0c,$f4
 .byte $f0,$00,$10,$00,$f0,$10,$10,$f0
 .byte $ec,$00,$14,$00,$ec,$14,$14,$ec
 .byte $e8,$00,$18,$00,$e8,$18,$18,$e8
 .byte $f0,$04,$10,$fc,$fc,$10,$04,$f0
flip_table_net:
 .byte 0,3,2,1,7,6,5,4

; c64_patdat0-29: all 30 real flight patterns (PATDAT.asm's patdat0-29),
; matching vecpatdl/vecpatdh's real 30-entry size - every pattern any
; of the 16 real waves can select is real, decoded data now, not a
; fallback.
c64_patdat0:
 .byte $86,9,$83,12,10,1,$86,13,$86,12,12,$83,13,6
c64_patdat1:
 .byte $97,13,$94,11,$98,12,6
c64_patdat7:
 .byte $93,13,$88,9,$82,4,$87,7,$86,15,$87,23,6
c64_patdat25:
 .byte $90,2,$83,9,$a0,2,$8d,48,6
c64_patdat2:
 .byte $88,12,$88,15,$88,12,10,100,$84,1,4,3,$84,3,12,6
c64_patdat3:
 .byte $88,9,$83,10,$88,11,$83,10,0,0
c64_patdat4:
 .byte 10,2,$87,9,4,12,12,$87,9,$87,11,10,2,4,12,$87,11,12,0,0
c64_patdat5:
 .byte $8d,12,$88,0,$84,3,$88,6,$88,5,$8d,20,6
c64_patdat6:
 .byte $84,18,$85,9,$86,18,$88,9,$85,18,$86,9,6
c64_patdat8:
 .byte $88,10,$84,21,$86,10,$84,5,$82,1,$84,4,$88,12,$84,8,$8b,15,6
c64_patdat9:
 .byte $85,9,$85,12,$85,8,$85,7,$85,3,$87,6,$86,2,$8e,13,$89,17,$8a,13,6
c64_patdat10:
 .byte $83,20,$83,24,$84,16,$84,8,$84,4,$84,1,$82,9,$88,5,$8a,13,$87,21,$85,10,6
c64_patdat11:
 .byte $86,13,$84,5,$85,9,$86,52,$89,9,$89,49,$84,10,$84,14,$85,54,$87,11,$93,51,6
c64_patdat12:
 .byte $88,6,$85,1,$8f,5,$8f,6,$88,5,$85,3,0,0
c64_patdat13:
 .byte $88,14,$85,54,$85,11,$84,51,$85,8,$85,52,$83,9,$87,13,$85,21,$87,29,6
c64_patdat14:
 .byte 10,1,$8c,13,$83,49,$82,9,$82,52,$81,11,$82,48,$81,8,$82,55,$82,15,$83,11,$82,54,$81,14,$82,50,$82,53,12,$87,13,6
c64_patdat15:
 .byte $87,16,$85,48,$83,12,$85,52,$86,17,$85,49,$83,13,$85,53,$88,18,6
c64_patdat16:
 .byte $8d,48,$82,52,$82,9,$82,49,$82,13,$82,53,$82,10,$82,50,$82,14,$82,54,$82,11,$82,51,$82,15,$82,55,$82,8,$82,48,$82,12,$82,52,$82,9,$82,49,$8e,53,6
c64_patdat17:
 .byte $8d,21,$83,49,$84,9,$85,12,$84,8,$83,15,$83,23,$84,15,$83,11,$84,14,$83,22,$83,14,$84,10,$85,13,$84,9,$83,52,$8d,20,$82,8,6
c64_patdat18:
 .byte $86,13,$86,14,0,0
c64_patdat19:
 .byte 10,3,$83,18,$81,50,12,$85,54,$84,11,$96,$40,10,1,$85,15,$84,8,$84,12,$83,52,$83,9,$83,13,$83,10,$83,14,$84,54,$88,11,12,$83,15,$84,55,$8c,8,6
c64_patdat20:
 .byte $8c,10,10,3,$81,$40,8,$81,$40,12,$89,20,6
c64_patdat21:
 .byte $94,14,$84,54,$85,11,$83,15,$83,55,$84,8,$82,48,$84,12,$82,52,$8c,9,$84,49,$83,13,$83,53,$83,10,$83,50,$84,14,$83,54,$86,19,$84,51,$86,19,6
c64_patdat22:
 .byte $87,18,$85,53,$83,13,$85,49,$86,17,$85,52,$83,12,$85,48,$88,16,6
c64_patdat23:
 .byte $9d,5,$86,9,$9d,6,$86,11,0,0
c64_patdat24:
 .byte $82,10,$83,13,$8d,49,$83,13,$82,10,$83,14,$8d,54,$83,14,0,0
c64_patdat26:
 .byte $a5,5,$90,6,$84,1,$90,4,$a8,7,6
; c64_patdat27/28: PATDAT.asm's patdat27 has NO terminator of its own -
; the real source's patdat28 label sits immediately after patdat27's
; last byte, so patdat27's own stream legitimately runs on into
; patdat28's bytes (a real, shared-tail quirk in the source, not a
; mistake - preserved here by simply not putting anything between the
; two labels, same as the source's own layout).
c64_patdat27:
 .byte $a4,9,$83,10,$a4,11
c64_patdat28:
 .byte $83,10,$a4,9,$83,10,$a4,11,14,2,27
c64_patdat29:
 .byte $c5,1,$c5,3,0,0

pattern_table_lo:
 .byte <c64_patdat0,<c64_patdat1,<c64_patdat2,<c64_patdat3,<c64_patdat4,<c64_patdat5,<c64_patdat6,<c64_patdat7
 .byte <c64_patdat8,<c64_patdat9,<c64_patdat10,<c64_patdat11,<c64_patdat12,<c64_patdat13,<c64_patdat14,<c64_patdat15
 .byte <c64_patdat16,<c64_patdat17,<c64_patdat18,<c64_patdat19,<c64_patdat20,<c64_patdat21,<c64_patdat22,<c64_patdat23
 .byte <c64_patdat24,<c64_patdat25,<c64_patdat26,<c64_patdat27,<c64_patdat28,<c64_patdat29
pattern_table_hi:
 .byte >c64_patdat0,>c64_patdat1,>c64_patdat2,>c64_patdat3,>c64_patdat4,>c64_patdat5,>c64_patdat6,>c64_patdat7
 .byte >c64_patdat8,>c64_patdat9,>c64_patdat10,>c64_patdat11,>c64_patdat12,>c64_patdat13,>c64_patdat14,>c64_patdat15
 .byte >c64_patdat16,>c64_patdat17,>c64_patdat18,>c64_patdat19,>c64_patdat20,>c64_patdat21,>c64_patdat22,>c64_patdat23
 .byte >c64_patdat24,>c64_patdat25,>c64_patdat26,>c64_patdat27,>c64_patdat28,>c64_patdat29

; alien_select_pattern: X = alien slot, A = pattern selector (bit7 =
; reflect, bits0-6 = pattern_table index). Points alien_pat_lo/hi,X at
; that pattern and resets alien_pat_off,X to 0 - used both at spawn and
; by DAT_NEWPAT mid-pattern. Preserves X.
alien_select_pattern:
    sta alien_pat_reflect,x
    and #$7F
    tay
    lda pattern_table_lo,y
    sta alien_pat_lo,x
    lda pattern_table_hi,y
    sta alien_pat_hi,x
    lda #0
    sta alien_pat_off,x
    rts

; alien_read_byte: X = alien slot. Returns the current pattern byte in
; A and advances alien_pat_off,X. Preserves X.
alien_read_byte:
    lda alien_pat_lo,x
    sta temp3
    lda alien_pat_hi,x
    sta temp3+1
    ldy alien_pat_off,x
    lda (temp3),y
    pha
    inc alien_pat_off,x
    pla
    rts

; alien_exec_instr: X = alien slot. Reads and executes instructions
; until one leaves a move ready to apply: a (magnitude,direction) pair
; (sets amp_should_move=1, alien_mult/alien_direct,X), DAT_DIE
; (deactivates - caller checks alien_active), DAT_NEWALIEN (spawns a
; child, sets amp_should_move=0 - the parent doesn't move this tick,
; matching the source's JMPmove5), or DAT_MVE (repositions directly and
; redraws itself, also amp_should_move=0). DAT_LOOP/DAT_NEWPAT/
; DAT_FOR_LOOP/DAT_NEXT/DAT_DROPBOMB all adjust state and loop back for
; the next instruction immediately (no tick cost), same as the source's
; "JMPmove7" endings.
amp_should_move:
 .byte 0

alien_exec_instr:
    jsr alien_read_byte
    bmi aei_direction
    cmp #DAT_LOOP
    beq aei_loop
    cmp #DAT_NEWPAT
    beq aei_newpat
    cmp #DAT_NEWALIEN
    bne aei_not_newalien
    jmp aei_newalien
aei_not_newalien:
    cmp #DAT_DIE
    bne aei_not_die
    jmp aei_die
aei_not_die:
    cmp #DAT_DROPBOMB
    beq aei_dropbomb
    cmp #DAT_FOR_LOOP
    beq aei_for_loop
    cmp #DAT_NEXT
    beq aei_next
    jmp aei_mve              ; DAT_MVE, or any unrecognized byte

aei_direction:
    and #$7F
    sta alien_mult,x
    jsr alien_read_byte
    ; Safety clamp: addrelx_tab/addrely_tab only have 56 real entries
    ; (0-55, verified against ROUT1.asm's actual .addrelx/.addrely
    ; data). c64_patdat19 (real src/PATDAT.asm - "EQUB&96:EQUB&40")
    ; contains a direction byte of 64, past the end of the real BBC's
    ; own table too - a genuine bug in the original 1986 data, not a
    ; transcription guess (reachable in play via patt31/32, wave 12+).
    ; Rather than silently invent a "correct" replacement value, the
    ; byte is kept exactly as the source has it, and just clamped here
    ; so an out-of-range direction can't read past our own tables into
    ; whatever data happens to follow.
    cmp #56
    bcc aei_dir_in_range
    lda #55
aei_dir_in_range:
    ldy alien_pat_reflect,x
    bpl aei_not_reflected
    cmp #48
    bcs aei_flip_acute
    pha
    and #$F8
    sta temp1                ; temp1 = speed-group bits (untouched by
                              ; the mirror - only the within-group
                              ; direction, bits 0-2, actually flips)
    pla
    and #7
    tay
    lda flip_table_net,y
    ora temp1                ; recombine with the speed-group bits -
                              ; missing this dropped them entirely,
                              ; corrupting the direction of any
                              ; reflected alien above the slowest speed
    jmp aei_not_reflected     ; net table already accounts for the EOR 7
aei_flip_acute:
    eor #7
aei_not_reflected:
    sta alien_direct,x
    rts

aei_loop:
    jsr alien_read_byte
    sta alien_pat_off,x
    jmp alien_exec_instr

aei_newpat:
    jsr alien_read_byte
    jsr alien_select_pattern
    jmp alien_exec_instr

aei_for_loop:
    jsr alien_read_byte
    sta alien_loop_count,x
    lda alien_pat_off,x
    sta alien_loop_start,x
    jmp alien_exec_instr

aei_next:
    lda alien_loop_count,x
    sec
    sbc #1
    sta alien_loop_count,x
    bmi aei_end_loop
    lda alien_loop_start,x
    sta alien_pat_off,x
aei_end_loop:
    jmp alien_exec_instr

aei_dropbomb:
    stx afb_saved_x              ; ALIENS4.asm's dat_dropbomb: only one time in four
    jsr demo_rand
    ldx afb_saved_x
    and #3
    bne aei_nobomb
    jsr alien_fire_bomb
aei_nobomb:
    jmp alien_exec_instr

; alien_fire_bomb: X = firing alien's slot (preserved). Spawns into the
; alien bullet pool at a cell just below the alien's current footprint,
; centered on it - same free-slot-search-or-drop pattern as
; spawn_player_bullet. Drops the shot instead of firing if the target
; cell would land at row 23+ (the flags/lives status area): alien
; bullets are XOR-drawn, and those rows' icons are own-palette overwrite
; objects, so XORing a bullet into one of those cells would desync
; exactly like the ship-adjacent bullet spawn bug already fixed in
; spawn_player_bullet.
afb_target_row:
 .byte 0
afb_target_col:
 .byte 0
afb_saved_x:
 .byte 0
afb_slot:
 .byte 0

alien_fire_bomb:
    stx afb_saved_x
    lda c64_curwave              ; BOMBS2.asm's init_bomb: none in the first three waves
    cmp #3
    bcc afb_drop
    lda alien_disp_row,x
    clc
    adc #2
    cmp #23
    bcs afb_drop
    sta afb_target_row
    lda alien_disp_col,x
    clc
    adc #1
    sta afb_target_col

    ldx #0
afb_find_slot:
    lda alien_bullet_active,x
    beq afb_spawn
    inx
    cpx #ALIEN_BULLET_COUNT
    bne afb_find_slot
    jmp afb_drop              ; pool full
afb_spawn:
    stx afb_slot
    ldy afb_saved_x              ; speed: a bomb dropped from the top of the screen is fast or slow at random, one
    lda alien_y,y                ; dropped lower is always slow
    clc
    adc #8
    and #$F8
    cmp #80
    lda #0
    bcs afb_speed
    jsr demo_rand
afb_speed:
    ldx afb_slot
    sta alien_bullet_fast,x
    lda #1
    sta alien_bullet_active,x
    inc alien_bullet_live_count
    lda afb_target_row
    sta alien_bullet_row,x
    lda afb_target_col
    sta alien_bullet_col,x
    jsr draw_alien_bullet_x
afb_drop:
    ldx afb_saved_x
    rts

aei_die:
    lda #0
    sta alien_active,x
    dec alien_live_count
    rts

aei_newalien:
    jsr alien_read_byte       ; A = child's pattern selector
    jsr alien_spawn_child
    lda #0
    sta amp_should_move
    rts

aei_mve:
    ; Resets to a fresh top-of-screen position (source: aly=72 BBC
    ; scanlines, alx=0) rather than a compass step - 72 kept as-is
    ; (scanline units need no rescaling, same reasoning as addrely_tab).
    lda #0
    sta alien_x,x
    lda #72
    sta alien_y,x
    jsr alien_refresh_display
    lda #0
    sta amp_should_move
    rts

; alien_spawn_child: X = parent alien slot (preserved), A = child's
; pattern selector byte. Finds a free pool slot and spawns a child
; there: a random type (0 or 1), a position 8 scanlines below the parent
; (matches ALIENS4.asm's "LDAaly,X:ADC#8"), the given pattern, and a
; fresh alien_hp/alien_score via init_alien_hp - same as any other
; spawn. The child's type is random 0 or 1, as in the source (not the parent's).
asc_pattern:
 .byte 0
asc_parent:
 .byte 0

alien_spawn_child:
    sta asc_pattern
    stx asc_parent
    ldx #0
asc_find_slot:
    lda alien_active,x
    beq asc_spawn
    inx
    cpx alien_pool_max         ; real ALIENS4.asm dat_newalien's
    bne asc_find_slot           ; "LDYaliensm1" free-slot search bound
    ldx asc_parent
    rts                        ; pool full - drop the spawn
asc_spawn:
    lda #1
    sta alien_active,x
    inc alien_live_count
    ldy asc_parent
    jsr rand                  ; dat_newal3: "JSRrand:AND#2 / ADC#12 / STAalgra,Y": the child is graphic 12 or 14 at random,
    and #2                    ; whatever its parent is (types 0 and 1: the first two of the alien shapes)
    lsr a
    sta alien_type,x
    jsr init_alien_hp         ; (and its hits, from alien_hits for that type, as the original's "LDAalien_hits,X:STAalcount,Y")
    lda alien_x,y
    sta alien_x,x
    lda alien_disp_col,y
    sta alien_disp_col,x
    lda alien_y,y
    clc
    adc #8                    ; real ALIENS4.asm's dat_newalien: "LDAaly,
    sta alien_y,x               ; X:ADC#8:STAaly,Y" - no clamp in the
                                  ; source, and none needed now that Y is
                                  ; unbounded (see y_to_row)
    jsr y_to_row
    sta alien_disp_row,x      ; derived from the real Y (scaled for
                               ; display), not copied from the parent's
                               ; own already-scaled disp_row
    lda #0
    sta alien_mult,x
    lda asc_pattern
    jsr alien_select_pattern
    ldx asc_parent
    rts

; alien_refresh_display: X = alien slot. Updates the cell the alien occupies (alien_disp_col/row,X: what the collision
; tests use) from alien_x/alien_y - shared by alien_apply_move (after a compass step) and aei_mve (direct
; reposition). Aliens are sprites, so nothing is drawn; the multiplexer reads alien_x/alien_y itself.
; ard_new_col/ard_new_row are dedicated scratch bytes: y_to_row clobbers Y and the callers keep their state in
; length/temp1.
ard_new_col:
 .byte 0
ard_new_row:
 .byte 0

; y_to_row: A = an alien's real BBC scanline (alien_y) -> A = the display cell row (0-24) it is on, through the same
; scanline -> screen line map the sprites use (spr_ymap in gen/tables.inc), so the collision cells follow what is
; drawn. Clobbers Y.
y_to_row:
    tay
    lda spr_ymap,y
    lsr a
    lsr a
    lsr a
    cmp #25
    bcc ytr_ok
    lda #24
ytr_ok:
    rts

alien_refresh_display:
    lda alien_x,x
    lsr a
    lsr a
    sta ard_new_col
    lda alien_y,x
    jsr y_to_row
    sta ard_new_row

    lda ard_new_col
    cmp alien_disp_col,x
    bne ard_redraw
    lda ard_new_row
    cmp alien_disp_row,x
    beq ard_done
ard_redraw:
    lda ard_new_col
    sta alien_disp_col,x
    lda ard_new_row
    sta alien_disp_row,x
ard_done:
    rts

; wrap_x_margin: A = an alien's x (colour pixels) after a step, as the 8-bit sum. ALIENS3.asm's check_x_wrap ("CMP#80:BCC / SBC#80",
; repeated) on the BBC's byte columns, which are 2 pixels each, so here: below 160 is as it is; 160-223 is a step off the right
; edge and comes round at 160 less; 224 and up is a step off the left edge (the 8-bit sum came out as 256 - something), which the BBC's
; own wrap brings to 16 columns (32 pixels) past where it would be (x = 0, one column left: 255 -> 175 -> 95 -> 15). The step is at
; most 6 columns, so the two ranges cannot meet. Returns the wrapped value in A.
wrap_x_margin:
    cmp #160
    bcc wxm_done
    cmp #224
    bcs wxm_left
    sbc #160-1                  ; (carry is clear after the compare: SBC subtracts one more)
    rts
wxm_left:
    sbc #224                    ; carry set
wxm_done:
    rts

; alien_apply_move: X = alien slot. Applies one compass step
; (addrelx_tab/addrely_tab[alien_direct,X]) to alien_x/alien_y. Neither
; axis ever kills the alien now - X wraps around the screen
; (wrap_x_margin) matching ALIENS3.asm's real check_x_wrap, and Y just
; accumulates as a plain 8-bit value, wrapping at 256 the same way the
; real aly byte would on real hardware ("Y wanders indefinitely" -
; ALIENS3.asm never bounds-checks it either). alien_y/alien_spawn_cur_y
; hold this real, unscaled position - only alien_refresh_display (and
; pas_spawn, at first draw) convert it to a displayable row, via
; y_to_row. A fixed
; deactivate-at-row-23 floor/ceiling was replaced with real-time
; scaling instead.
;
; Decrements alien_mult,X itself (matching move4's "LDXprocst:
; DECalmult,X", which runs on EVERY call including the one right after
; a fresh magnitude is set, not just later repeats) - alien_tick_one
; used to also decrement before calling this, which double-counted the
; first move of each direction (7 applications of a magnitude-6
; instruction instead of 6).
alien_apply_move:
    dec alien_mult,x
    ldy alien_direct,x
    lda alien_x,x
    clc
    adc addrelx_tab,y
    jsr wrap_x_margin
    sta alien_x,x
    lda alien_y,x
    clc
    adc addrely_tab,y          ; wraps mod 256 via plain 8-bit overflow -
    sta alien_y,x                ; no clamp/deactivate needed, matches
                                   ; real aly's own unbounded behavior
    jmp alien_refresh_display

; alien_tick_one: X = alien slot (already confirmed active by the
; caller). If alien_mult,X is still counting down, just applies the
; current direction again (matches move4's fast path - no pattern byte
; is read). Otherwise runs the interpreter for one instruction-chain and
; applies whatever it leaves ready, unless a death/spawn/reposition
; already handled everything (amp_should_move=0).
alien_tick_one:
    lda alien_mult,x
    beq atx_read
    jmp alien_apply_move     ; alien_apply_move itself decrements
                              ; alien_mult now (see its own comment) -
                              ; doing it here too double-counted the
                              ; first move after a fresh direction read
atx_read:
    lda #1
    sta amp_should_move
    jsr alien_exec_instr
    lda alien_active,x
    beq atx_done
    lda amp_should_move
    beq atx_done
    jmp alien_apply_move
atx_done:
    rts

; alien_move_tick: ALIENS3.asm's move_the_aliens. Once per game loop pass it deals with ALIEN_PROCESS (the
; original's `process` = 6) slots, round-robin through the pool (alien_procst, wrapping at alien_pool_max =
; the original's `aliens`): a live alien takes one step, an exploding one a frame of its explosion (every
; other cycle, the original's expldelay), a free slot nothing. Each time the cycle wraps, the spawn
; countdowns tick once (process_aliens). So an alien steps 6/pool_size times per pass, and the spawn rate
; follows it - measured on the original, run headless: 0.5-0.6 steps per alien per pass in the early waves,
; 33-42 steps a second at the BBC's pass rate, which this reaches by running one pass per frame.
ALIEN_PROCESS = 6
alien_procst:
 .byte 0
alien_expldelay:
 .byte 0
amt_left:
 .byte 0

alien_move_tick:
    lda alien_pool_max
    beq amt_rts
    lda #ALIEN_PROCESS
    sta amt_left
amt_loop:
    ldx alien_procst
    lda alien_active,x
    beq amt_next
    lda alien_exploding,x
    bne amt_explode
    jsr alien_tick_one
    jmp amt_next
amt_explode:
    lda alien_expldelay
    and #1
    bne amt_next
    ldx alien_procst
    jsr alien_explode_tick
amt_next:
    inc alien_procst
    lda alien_procst
    cmp alien_pool_max
    bcc amt_more
    lda #0
    sta alien_procst
    inc alien_expldelay
    lda game_state
    cmp #GS_PLAYING
    bne amt_more
    jsr process_alien_spawns
amt_more:
    dec amt_left
    bne amt_loop
amt_rts:
    rts

; --- The player ship: decoded directly from the BBC object file, not
; guessed or sampled from a screenshot. FLAGS.asm's INIT.asm calls
; JSR sprite with a pointer taken from graph+36/37 (graph = &297A, the
; load address of object/O.GRAPHIC - see CONST.asm); that pointer is
; $2FA0, i.e. file offset $2FA0-$297A = 1574, and CONST.asm's mywidth=6/
; myheight=16 give its size: 6 BBC bytes (12 BBC pixels) wide by 16
; scanlines tall - exactly a 3-cell by 2-cell block at native width
; (1 BBC pixel = 1 C64 color-pixel, the same equivalence used for the
; text and flags - see the file header).
;
; The real ship uses all 8 BBC MODE 2 colors; reduced here to white/
; yellow/cyan + black (the 3-non-black-per-cell limit - same tradeoff as
; the star field). Frequency in the real data (black 89, yellow 37,
; white 36, cyan 15, green 8, magenta 3, blue 2, red 2 pixels) picked
; the keepers: white and yellow stay as-is (by far the two biggest
; blocks - hull outline and hull fill), green folds into white (mostly
; adjacent to it, the wingtip outline), and cyan absorbs blue/magenta/
; red (all minor engine/thruster accents already inside the cyan engine
; block). ship_bitmap is 6 cells' worth of C64 multicolor bytes, top row
; (cols 0-2) then bottom row (cols 0-2), 8 bytes/cell, matching how
; compute_ship_addrs/draw_ship walk it.
; Vertical range confined to a lower band, not the full screen - real
; BBC data, not a guess: ROUT3.asm clamps myy to 165-234 (out of 256
; scanlines), the bottom ~27% of the screen. Same proportion applied to
; C64's 200 scanlines/25 rows: 165/256=64% -> row16, 234/256=91% ->
; row22, and since the ship is 2 rows tall, its TOP row has to stop one
; short of that (21, not 22) to keep its BOTTOM row off row23 (the
; flags/lives HUD). This also frees the whole upper 2/3 of the screen
; for aliens - "maximize play area vs BBC" - rather than the ship being
; able to wander anywhere onscreen.
SHIP_START_ROW  = 20

; ship_home_row: the row the ship starts a life on. In the demo it sits on the very bottom row (a port choice: the
; demo never moves up or down, and down there it is clear of the aliens).
ship_home_row:
    lda demo_flag
    beq shr_game
    lda #SHIP_MAX_ROW
    rts
shr_game:
    lda #SHIP_START_ROW
    rts

SHIP_START_COL  = 18
SHIP_MIN_COL    = 0
SHIP_MAX_COL    = 37     ; 40 cells - 3 wide
SHIP_MIN_ROW    = 16
SHIP_MAX_ROW    = 23     ; the ship is a sprite now, so it may fly over the flags/lives rows as the original's does (it
                         ; reaches scanline 234 of 256 = line ~183 of 200)
SHIP_MATRIX_BYTE   = $17 ; hi-nibble=1 (white, pattern 01), lo-nibble=7 (yellow, pattern 10)
SHIP_COLORRAM_BYTE = $03 ; cyan (pattern 11)

; compute_ship_addrs: A = leftmost column (0-39) of the ship's 3-cell
; span; ship_row (0-24) = its top row. Sets temp3 (word) = bitmap
; address of cell (ship_row, col), temp4 (word) = screen-matrix address
; of that cell, temp2 (word) = the matching color-RAM address. Row is
; now a variable (up/down movement), so this needs one runtime multiply
; (ship_row*40, via repeated add - ship_row is at most 24, and this only
; runs on an actual move-tick, not every frame) - everything else is
; derived from that same (ship_row*40+col) cell index by shifting (*8
; for the bitmap byte offset) or adding a base page.
compute_ship_addrs:
    sta temp1              ; temp1 = col (see file header on temp1/temp/
                            ; colour aliasing - free here)

    lda #0
    sta temp4
    sta temp4+1
    lda ship_row
    beq csa_row40_done
    sta length              ; length = loop counter (documented scratch,
                             ; free here - see file header)
csa_row40_loop:
    lda temp4
    clc
    adc #40
    sta temp4
    lda temp4+1
    adc #0
    sta temp4+1
    dec length
    bne csa_row40_loop
csa_row40_done:
    lda temp4
    clc
    adc temp1
    sta temp4
    lda temp4+1
    adc #0
    sta temp4+1              ; temp4 = ship_row*40 + col (no page base yet)

    lda temp4
    sta temp3
    lda temp4+1
    sta temp3+1
    asl temp3
    rol temp3+1
    asl temp3
    rol temp3+1
    asl temp3
    rol temp3+1              ; temp3 = (ship_row*40+col) * 8
    lda temp3
    clc
    adc #<$6000
    sta temp3
    lda temp3+1
    adc #>$6000
    sta temp3+1              ; temp3 = bitmap address

    lda temp4
    clc
    adc #<$D800
    sta temp2
    lda temp4+1
    adc #>$D800
    sta temp2+1              ; temp2 = color-RAM address

    lda temp4
    clc
    adc #<$4000
    sta temp4
    lda temp4+1
    adc #>$4000
    sta temp4+1              ; temp4 = screen-matrix address
    rts

; draw_ship / erase_ship: the ship is hardware sprite 7 (SPRMUX.asm). draw_ship (re)positions it from
; ship_col/ship_row; erase_ship does nothing because a move is just draw_ship at the new cell, and ship_hide
; takes it off the screen. The old bitmap erase lives on as erase_ship_cells: the ship's explosion is
; still drawn in the bitmap, and erase_ship_cells clears it afterwards.
draw_ship:
    jmp spr_ship_show

erase_ship:
    rts

ship_hide:
    jmp spr_ship_hide

; erase_ship_cells: blanks the 3x2 cells of the ship's burst (the explosion is drawn in the bitmap) and puts back
; any star the burst had hidden there.
esc_cell:
 .byte 0
esc_moff:                       ; matrix/colour-RAM offset of each of the 6 cells
 .byte 0,1,2,40,41,42
esc_boff_lo:                    ; bitmap offset of each, low and high byte (8 bytes a cell, 320 a row)
 .byte 0,8,16,64,72,80
esc_boff_hi:
 .byte 0,0,0,1,1,1
esc_base_lo:
 .byte 0
esc_base_hi:
 .byte 0

erase_ship_cells:
    lda ship_col
    jsr compute_ship_addrs
    lda temp3
    sta esc_base_lo
    lda temp3+1
    sta esc_base_hi
    lda #0
    sta esc_cell
esc_loop:
    ldx esc_cell
    ldy esc_moff,x
    lda #$73
    sta (temp4),y
    lda #4
    sta (temp2),y
    lda esc_base_lo
    clc
    adc esc_boff_lo,x
    sta temp3
    lda esc_base_hi
    adc esc_boff_hi,x
    sta temp3+1
    ldy #7
    lda #0
esc_clear:
    sta (temp3),y
    dey
    bpl esc_clear
    lda temp3
    sta sce_range_lo
    lda temp3+1
    sta sce_range_hi
    lda #8
    sta sce_range_len
    jsr star_restore_range
    inc esc_cell
    lda esc_cell
    cmp #6
    bne esc_loop
    rts

; --- Ship death - ROUT2.asm's .crash: erase the ship, lose a life, kill
; every active alien and bullet outright (no per-alien explosion cascade
; on top of the ship's own - matches the source's "mark them all dead",
; kept simple rather than layering two explosion animations at once),
; then run the ship's own burst before either respawning or, out of
; lives, returning to the title. game_state gates game_loop: normal play
; only runs while GS_PLAYING; the explosion and its aftermath run on
; their own while GS_SHIP_EXPLODING, so a stray alien/bullet collision
; can't fire again mid-explosion.
GS_PLAYING        = 0
GS_SHIP_EXPLODING = 1
GS_GAME_OVER       = 2
game_state:
 .byte GS_PLAYING
ship_explode_timer:
 .byte 0
SHIP_EXPLODE_SLOWDOWN = 4
ship_explode_count:
 .byte 0

ship_crash:
    jsr ship_hide
    lda #0                       ; ROUT4/INIT: the game is over when a ship is lost with no spare left
    sta lives_out
    lda lives_count
    bne sc_spare
    inc lives_out
    jmp sc_lives_done
sc_spare:
    dec lives_count
sc_lives_done:

    ldx #0
sc_clear_aliens:
    lda alien_active,x
    beq sc_ca_next
    lda #0
    sta alien_active,x
    sta alien_exploding,x
    dec alien_live_count
sc_ca_next:
    inx
    cpx #ALIEN_COUNT
    bne sc_clear_aliens

    ldx #0
sc_clear_bullets:
    lda bullet_active,x
    beq sc_cb_next
    ; Same protected-row guard move_bullets uses: draw_bullet_x XOR-
    ; erases, but a bullet caught mid-transit through row 0/23/24 was
    ; never actually drawn there (move_bullets already skips it) - erase
    ; it unconditionally here and the XOR toggle bakes a bullet-shaped
    ; hole into the score bar/flags instead of removing it. This was
    ; the real "leftover bullet on screen" bug.
    lda bullet_row,x
    sta temp1
    jsr is_row_protected
    lda star_row_protected
    bne sc_cb_deactivate
    jsr draw_bullet_x
sc_cb_deactivate:
    lda #0
    sta bullet_active,x
sc_cb_next:
    inx
    cpx #BULLET_COUNT
    bne sc_clear_bullets

    ldx #0
sc_clear_abullets:
    lda alien_bullet_active,x
    beq sc_cab_next
    lda alien_bullet_row,x
    sta temp1
    jsr is_row_protected
    lda star_row_protected
    bne sc_cab_deactivate
    jsr draw_alien_bullet_x
sc_cab_deactivate:
    lda #0
    sta alien_bullet_active,x
    dec alien_bullet_live_count
sc_cab_next:
    inx
    cpx #ALIEN_BULLET_COUNT
    bne sc_clear_abullets

    jsr hide_zone_message        ; (after the bullets: they skip the message's row while it is up)

    lda lives_out
    bne sc_no_icon
    jsr redraw_lives_after_loss
sc_no_icon:
    lda #SFX_CRASH
    jsr sfx_play
    lda demo_flag
    bne sc_no_tune
    lda #MUS_LOST
    jsr music_start
sc_no_tune:

    lda #0
    sta ship_explode_count
    sta ship_explode_timer      ; frame index, counts UP - see ship_explode_tick
    lda #GS_SHIP_EXPLODING
    sta game_state
    rts

; ship_explode_tick_throttled: called every game_loop frame while
; GS_SHIP_EXPLODING - throttles the raw flicker (see alien_explode_tick,
; same idea) so it's visible rather than a single-frame blur, then, once
; ship_explode_tick has decided the animation is over, leaves game_state
; at either GS_PLAYING (respawned) or GS_GAME_OVER for game_loop itself
; to act on (game_loop does the "jmp title_wait_loop" - see
; game_loop_escape - keeping this call one JSR level shallower than a
; jump-away-from-here would, so the stack stays balanced across many
; games in one sitting).
ship_explode_tick_throttled:
    inc ship_explode_count
    lda ship_explode_count
    cmp #SHIP_EXPLODE_SLOWDOWN
    bcc sett_rts
    lda #0
    sta ship_explode_count
    jsr ship_explode_tick
sett_rts:
    rts

ship_explode_tick:
    lda ship_explode_timer
    cmp #EXPLOSION_FRAME_COUNT
    bcs she_finish
    sta explosion_frame_num
    lda ship_col
    jsr compute_ship_addrs
    jsr draw_explosion_here
    inc ship_explode_timer
    rts
she_finish:
    lda demo_flag                ; ROUT4.asm's die_loop waits for the lost-life tune before going on
    bne she_go
    jsr music_busy
    beq she_go
    rts
she_go:
    jsr erase_ship_cells
    jsr draw_level_flags         ; the burst may have been drawn over the flags/lives/KS rows at the bottom
    jsr draw_lives_icons
    jsr draw_sound_indicator
    lda lives_out
    bne she_over
    lda #SHIP_START_COL
    sta ship_col
    jsr ship_home_row
    sta ship_row
    jsr draw_ship
    lda wave_off                 ; INIT.asm's next_life: the pool is cleared and set to the wave's size, and "DECwavoff" makes
    pha                          ; the group that was in progress the next one to load, so the wave goes on from there, not
    jsr init_alien_wave          ; from its first group
    pla
    beq she_replay_none
    sec
    sbc #1
    sta wave_off
she_replay_none:
    lda #0                       ; rstall: the alien round-robin starts again from slot 0, the fire delay is clear
    sta alien_procst
    sta fire_delay
    lda #GS_PLAYING
    sta game_state
    jsr show_zone_message        ; first_life again
    lda lives_count              ; INIT.asm's next_life: the last spare ship has just been used
    bne she_rts
    lda #SFX_LSTMAN
    jmp sfx_play
she_rts:
    rts
she_over:
    lda demo_flag
    bne she_over_no_tune
    lda #MUS_OVER
    jsr music_start
    jsr show_game_over
she_over_no_tune:
    lda #GS_GAME_OVER
    sta game_state
    rts

; --- Collision detection. All three checks work in cell coordinates -
; the same grid alien_disp_col/row, ship_col/row and bullet_row/col are
; already drawn from, not a separate physics space - so a future pass
; that needs real per-cell ownership (to also fix the deferred stuck-star
; and alien-overlap-flicker bugs) can build on these exact box tests
; rather than a new coordinate system.
;
; check_bullet_alien_collisions: each active player bullet (a single
; cell) against each active, not-already-exploding alien's 3-wide x
; 2-tall footprint (alien_disp_col/row - the DISPLAYED position, matching
; what's actually on screen). On a hit: erase the bullet, dock one
; alien_hp; at 0, award alien_score_table[type] and start the alien's own
; explosion (see alien_explode_tick) rather than deactivating outright.
check_bullet_alien_collisions:
    ldx #0
cbac_bullet_loop:
    lda bullet_active,x
    beq cbac_next_bullet
    lda bullet_col,x         ; (kept in temp1/temp2 for the scan; this bullet's own work after a hit never needs them again)
    sta temp1
    lda bullet_row,x
    sta temp2
    ldy #0
cbac_alien_loop:
    lda temp1                ; the column test first (it throws out nearly every alien): bullet column - alien column in 0-2
    sec                      ; (a bullet to the left of the alien wraps round to 253 or more, so one compare does both limits)
    sbc alien_disp_col,y
    cmp #3
    bcs cbac_next_alien
    lda temp2                ; and the row: 0-1
    sec
    sbc alien_disp_row,y
    cmp #2
    bcs cbac_next_alien
    lda alien_active,y       ; only now whether the alien is there and whole
    beq cbac_next_alien
    lda alien_exploding,y
    bne cbac_next_alien

    sty cbac_saved_y         ; draw_bullet_x uses Y as its own 0-7 byte-
    jsr draw_bullet_x         ; loop counter and never restores it - left
    ldy cbac_saved_y          ; uncorrected, every alien_hp/alien_exploding/
                               ; alien_type write just below would land on
                               ; whatever slot Y=8 happens to be (one past
                               ; the end of these ALIEN_COUNT=8 arrays),
                               ; corrupting adjacent memory on every kill
    lda #0
    sta bullet_active,x
    lda alien_hp,y          ; DEC has no absolute,Y mode - load/sub/store
    sec
    sbc #1
    sta alien_hp,y
    bne cbac_next_bullet

    lda #1
    sta alien_exploding,y
    lda #0
    sta alien_explode_timer,y   ; frame index, counts UP - see alien_explode_tick

    stx cbac_saved_x
    lda alien_type,y
    tax
    lda alien_score_table,x
    jsr add_score
    lda #SFX_HIT
    jsr sfx_play
    ldx cbac_saved_x
    jmp cbac_next_bullet

cbac_next_alien:
    iny
    cpy alien_pool_max         ; real ROUT2.asm collis2's "LDXaliensm1"
    bne cbac_alien_loop          ; bound
cbac_next_bullet:
    inx
    cpx #BULLET_COUNT
    bne cbac_bullet_loop
    rts
cbac_saved_x:
 .byte 0
cbac_saved_y:
 .byte 0

; check_alien_bullet_ship_collision: each active alien bullet (a single
; cell) against the ship's 3x2 footprint. On a hit, erases the bullet and
; hands off to ship_crash - stops scanning immediately after (ship_crash
; already cleared this whole pool anyway).
check_alien_bullet_ship_collision:
.ifdef CHEAT
    lda cheat_god
    beq :+
    rts
:
.endif
    ldx #0
cabs_loop:
    lda alien_bullet_active,x
    beq cabs_next
    lda alien_bullet_col,x
    cmp ship_col
    bcc cabs_next
    sec
    sbc ship_col
    cmp #3
    bcs cabs_next
    lda alien_bullet_row,x
    cmp ship_row
    bcc cabs_next
    sec
    sbc ship_row
    cmp #2
    bcs cabs_next
    jsr draw_alien_bullet_x
    lda #0
    sta alien_bullet_active,x
    dec alien_bullet_live_count
    jsr ship_crash
    rts
cabs_next:
    inx
    cpx #ALIEN_BULLET_COUNT
    bne cabs_loop
    rts

; check_alien_ship_collision: direct alien-vs-ship contact, each active,
; not-already-exploding alien's 3x2 footprint against the ship's own
; (both the same size, so a plain absolute-difference test on each axis
; is enough - see the two negate-if-negative blocks below).
check_alien_ship_collision:
.ifdef CHEAT
    lda cheat_god
    beq :+
    rts
:
.endif
    ldx #0
cas_loop:
    lda alien_active,x
    beq cas_next
    lda alien_exploding,x
    bne cas_next

    lda alien_disp_col,x
    sec
    sbc ship_col
    bcs cas_col_pos
    eor #$FF
    clc
    adc #1
cas_col_pos:
    cmp #3
    bcs cas_next

    lda alien_disp_row,x
    sec
    sbc ship_row
    bcs cas_row_pos
    eor #$FF
    clc
    adc #1
cas_row_pos:
    cmp #2
    bcs cas_next

    jsr ship_crash
    rts
cas_next:
    inx
    cpx alien_pool_max         ; real ROUT2.asm collis2's "LDXaliensm1"
    bne cas_loop                 ; bound (same collision routine as the
    rts                          ; bullet-alien check above)

; clear_screen: blanks the bitmap and resets screen-matrix/color RAM to
; the star field's 3 background colors (see STARS.asm) - shared by the
; boot-time title setup and by the transition into the game, since both
; need to start from the same blank state.
clear_screen:
    lda #$FE                 ; the score field is blank now: redraw_score must draw every block
    ldx #6
cs_shown:
    sta score_shown,x
    dex
    bpl cs_shown
    ; Clear the full bitmap (8000 bytes, 32 pages - a little more than
    ; needed, $6000-$7FFF is exactly 8K).
    lda #<$6000
    sta temp2
    lda #>$6000
    sta temp2+1
    ldx #32
    lda #0
clear_bitmap_page:
    ldy #0
clear_bitmap_byte:
    sta (temp2),y
    iny
    bne clear_bitmap_byte
    inc temp2+1
    dex
    bne clear_bitmap_page

    ; Screen-matrix (1000 bytes, rounded up to 4 pages): default
    ; background cell hi-nibble=7 (yellow), lo-nibble=3 (cyan) - 2 of the
    ; moving star field's 3 colors; the 3rd (color RAM low-nibble) is set
    ; below.
    lda #<$4000
    sta temp2
    lda #>$4000
    sta temp2+1
    ldx #4
    lda #$73
clear_screenmatrix_page:
    ldy #0
clear_screenmatrix_byte:
    sta (temp2),y
    iny
    bne clear_screenmatrix_byte
    inc temp2+1
    dex
    bne clear_screenmatrix_page

    lda #<$D800
    sta temp2
    lda #>$D800
    sta temp2+1
    ldx #4
    lda #4                ; magenta/purple - the star field's 3rd color
                        ; (C64 color 5 is green, not magenta - that was a
                        ; mix-up with the BBC's own palette numbering)
clear_colorram_page:
    ldy #0
clear_colorram_byte:
    sta (temp2),y
    iny
    bne clear_colorram_byte
    inc temp2+1
    dex
    bne clear_colorram_page

    ; star_hidden must also reset here: a star evicted (hidden) by a ship/
    ; alien that was still on screen the moment clear_screen ran would
    ; otherwise stay marked hidden forever after - nothing else ever
    ; clears it (star_restore_range only fires when the object that
    ; covered it erases a now-uncovered cell, and after a full screen
    ; wipe there's no object left to do that) - so movestars would skip
    ; drawing that star for the rest of the program's life. A fresh
    ; screen has nothing covering anything, so every star starts unhidden.
    lda #0
    ldx #0
csh_loop:
    sta star_hidden,x
    inx
    cpx #(3*31)
    bne csh_loop
    rts

; process_demo: matches ROUT3.asm's own process_demo - only does anything
; while demo_flag is set, and even then only every demo_count frames:
; picks a fresh random left/right direction (demo_direction, its bit7 -
; checked the same way BBC checks BMI/BPL - is all handle_ship_input's
; demo branch below reads) and a new randomized count (10-25) until the
; next change, straight from "LDArand1+1:STAdemo_direction /
; AND#15:ADC#10:STAdemo_count" - reusing rand1+1 directly rather than a
; fresh JSR rand call, same as the source.
process_demo:
    lda demo_flag
    beq pd_done
    dec demo_count
    bpl pd_done                  ; (the original's BPL: the first call, from 255, picks at once)
    jsr demo_rand                ; the original's rand1+1 barely changes between picks, so the ship kept drifting right
    sta demo_direction
    jsr demo_rand
    and #15
    clc
    adc #10
    sta demo_count
pd_done:
    rts

; demo_rand: a 16-bit LFSR run 8 steps per call, mixed with the raster line; the seed is never reset, so every
; demo plays differently.
demo_rng:
 .word $ACE1
demo_rand:
    ldx #8
dr_step:
    asl demo_rng
    rol demo_rng+1
    bcc dr_next
    lda demo_rng
    eor #$2D
    sta demo_rng
dr_next:
    dex
    bne dr_step
    lda demo_rng
    eor demo_rng+1
    eor $D012
    rts

; demo_fire_count/demo_process_fire: demo mode has no key to edge-detect
; (BOMBS1.asm's demo branch skips the key/joystick read entirely and
; just fires whenever off cooldown), so this just tries to spawn a
; bullet every DEMO_FIRE_INTERVAL frames while demo_flag is set -
; spawn_player_bullet itself is a no-op if the pool's already full, same
; as the real cooldown BOMBS1.asm's bombdel provides.
DEMO_FIRE_INTERVAL = 20
demo_fire_count:
 .byte 0

demo_process_fire:
    lda demo_flag
    beq dpf_done
    inc demo_fire_count
    lda demo_fire_count
    cmp #DEMO_FIRE_INTERVAL
    bcc dpf_done
    lda #0
    sta demo_fire_count
    jsr spawn_player_bullet
dpf_done:
    rts

; --- Level-number flags, bottom-left corner (rows 23-24) - NOT a lives
; display (that's the separate icon below, bottom-right): FLAGS.asm's
; flagson draws this from `temp` = curwave+1, i.e. the wave/level number,
; broken into batches of 10, then 5, then however many 1s are left over
; (see flagson's flag0/flag1/flag2 dispatch, which picks flaggra block
; 0/27/54 accordingly) - like a tally, not a fixed "3 lives" icon set.
; flaggra holds all 3 variants (27 bytes each): block 1 (X=0, "x10"),
; block 2 (X=27, "x5"), block 3 (X=54, "x1" - the one decoded and drawn
; here). Decoded from the REAL BBC source, not sampled from a screenshot
; (addres/addres1 640 bytes apart = one MODE 2 character row, confirmed
; against the Advanced User Guide's Appendix F memory map; flagson's Y
; indices address 4 consecutive 2-pixel-wide byte-columns within that
; row, each byte decoded with the confirmed bit format):
;   . R . . . . . .   (R=red pole, M=magenta body, B=blue stripe)
;   . R M . . . . .
;   . R M M . . . .
;   . R M B M . . .
;   . R M B M M . .
;   . R M B M M M .
;   . R M B M M . .
;   . R M B M . . .
;   . R M M . . . .
;   . R M . . . . .
;   . R . . . . . .   (x6 rows - bare pole)
; level_ones: the real, uncapped displayed level number (c64_curwave+1),
; incremented each time a wave clears - see advance_to_next_wave.
level_ones:
 .byte 1

; FLAG_MAX_ICONS: how many 2-cell icon slots draw_level_flags will ever
; touch (cols 0,2,4,...) - real headroom before the row would reach
; LIVES_RIGHT_COL=38's icons; a level needing more than this many icons
; even after real x10/x5 batching (i.e. 140+) just clips, the same
; practical limit the original 40-column screen would have faced too.
FLAG_MAX_ICONS = 14
dlf_tens:
 .byte 0
dlf_five:
 .byte 0
dlf_ones:
 .byte 0
dlf_slot:
 .byte 0

; draw_level_flags: real FLAGS.asm tally (flagson's flag0/flag1/flag2
; dispatch, traced from src/FLAGS.asm) - decomposes level_ones into as
; many x10 icons as fit, then at most one x5, then the remainder as x1
; icons, NOT one icon per level (which is what this used to do, capped
; at 8 specifically because nothing past "8 individual flags" could
; look right without the real x10/x5 graphics). Always redraws every
; slot up to FLAG_MAX_ICONS (icon or blank) rather than only ever
; appending, because the composition can change in ways that aren't a
; simple append - e.g. level 9 (nine x1 icons) -> level 10 (one x10
; icon) replaces the whole row, it doesn't grow it. Real BBC's own
; flagson never erases (XOR-only) - not replicated here since our own-
; palette draw can just redraw cleanly instead of needing that trick.
draw_level_flags:
    lda #0
    sta dlf_tens
    lda level_ones
dlf_div10:
    cmp #10
    bcc dlf_div10_done
    sec
    sbc #10
    inc dlf_tens
    jmp dlf_div10
dlf_div10_done:
    sta dlf_ones              ; dlf_ones = level_ones mod 10 (0-9), temp

    lda #0
    sta dlf_five
    lda dlf_ones
    cmp #5
    bcc dlf_fives_done         ; <5: no x5 icon, dlf_ones (0-4) stands
    sbc #5                      ; carry already set by the cmp above
    sta dlf_ones                ; dlf_ones = remainder-5 (0-4)
    lda #1
    sta dlf_five
dlf_fives_done:

    lda #0
    sta dlf_slot
dlf_slot_loop:
    lda dlf_slot
    cmp #FLAG_MAX_ICONS
    beq dlf_done
    asl a                    ; A = column = slot*2
    pha

    lda dlf_slot
    cmp dlf_tens
    bcs dlf_try_five
    pla
    jsr draw_one_flag10
    jmp dlf_slot_next

dlf_try_five:
    sec
    sbc dlf_tens
    cmp dlf_five
    bcs dlf_try_ones
    pla
    jsr draw_one_flag5
    jmp dlf_slot_next

dlf_try_ones:
    sec
    sbc dlf_five
    cmp dlf_ones
    bcs dlf_blank
    pla
    jsr draw_one_flag
    jmp dlf_slot_next

dlf_blank:
    pla
    jsr erase_flag_cell
dlf_slot_next:
    inc dlf_slot
    jmp dlf_slot_loop
dlf_done:
    rts

; draw_one_flag/draw_one_flag5/draw_one_flag10: A = starting column of
; a 2-cell-wide flag icon at the fixed rows 23-24. Each icon type's 4
; 8-byte quadrants (top_left/top_right/bottom_left/bottom_right) are
; declared back to back, so a single base pointer + y offsets 0-31
; covers all 4. dof_colorram is the same (6, blue) for all three real
; icons - only ever used by the tl/bl cells - but the matrix bytes
; differ in the br cell (x1's is magenta-only, $04; x10/x5 genuinely
; need both blue and magenta there, $64), so each routine copies its
; own real per-type matrix into the shared dof_matrix scratch before
; falling into draw_flag_generic, rather than one fixed array.
dof_matrix:
 .res 4
dof_colorram:
 .byte 6

flag10_matrix:
 .byte $42, $64, $42, $64
flag5_matrix:
 .byte $42, $64, $42, $64
flag1_matrix:
 .byte $42, $64, $42, $04

draw_one_flag10:
    sta temp1
    ldy #3
dof10_copy_matrix:
    lda flag10_matrix,y
    sta dof_matrix,y
    dey
    bpl dof10_copy_matrix
    lda #<flag10_top_left
    sta dof_ptr
    lda #>flag10_top_left
    sta dof_ptr+1
    jmp draw_flag_generic

draw_one_flag5:
    sta temp1
    ldy #3
dof5_copy_matrix:
    lda flag5_matrix,y
    sta dof_matrix,y
    dey
    bpl dof5_copy_matrix
    lda #<flag5_top_left
    sta dof_ptr
    lda #>flag5_top_left
    sta dof_ptr+1
    jmp draw_flag_generic

draw_one_flag:
    sta temp1
    ldy #3
dof1_copy_matrix:
    lda flag1_matrix,y
    sta dof_matrix,y
    dey
    bpl dof1_copy_matrix
    lda #<flag_top_left
    sta dof_ptr
    lda #>flag_top_left
    sta dof_ptr+1
    ; fall through

draw_flag_generic:
    ; bitmap: compute the top-left cell's address once; the other 3
    ; cells are fixed byte offsets from it (+8 = one cell right, +320 =
    ; one row down), not each independently recomputed from col*8.
    lda temp1
    asl a
    asl a
    asl a
    clc
    adc #<($6000+23*40*8)
    sta temp3
    lda #0
    adc #>($6000+23*40*8)
    sta temp3+1
    ldy #0
dof_tl:
    lda (dof_ptr),y
    sta (temp3),y
    iny
    cpy #8
    bne dof_tl

    ; dof_ptr (the SOURCE) advances by 8 to the next quadrant, and Y
    ; resets to 0 so the DESTINATION write is relative to the newly-
    ; advanced temp3 - using one continuously-incrementing Y for both
    ; (as this used to) writes quadrants tr/bl/br 8/16/24 bytes past
    ; their real cells instead of into them ("truncated flags").
    lda dof_ptr
    clc
    adc #8
    sta dof_ptr
    bcc dof_ptr_ok1
    inc dof_ptr+1
dof_ptr_ok1:
    lda temp3
    clc
    adc #8
    sta temp3
    lda temp3+1
    adc #0
    sta temp3+1
    ldy #0
dof_tr:
    lda (dof_ptr),y
    sta (temp3),y
    iny
    cpy #8
    bne dof_tr

    lda dof_ptr
    clc
    adc #8
    sta dof_ptr
    bcc dof_ptr_ok2
    inc dof_ptr+1
dof_ptr_ok2:
    lda temp3
    clc
    adc #<(320-8)
    sta temp3
    lda temp3+1
    adc #>(320-8)
    sta temp3+1
    ldy #0
dof_bl:
    lda (dof_ptr),y
    sta (temp3),y
    iny
    cpy #8
    bne dof_bl

    lda dof_ptr
    clc
    adc #8
    sta dof_ptr
    bcc dof_ptr_ok3
    inc dof_ptr+1
dof_ptr_ok3:
    lda temp3
    clc
    adc #8
    sta temp3
    lda temp3+1
    adc #0
    sta temp3+1
    ldy #0
dof_br:
    lda (dof_ptr),y
    sta (temp3),y
    iny
    cpy #8
    bne dof_br

    ; screen-matrix: same idea - one base (+col, no *8 needed, 1 byte/
    ; cell), then +1/+40/+41 for the other 3 cells.
    lda temp1
    clc
    adc #<($4000+23*40)
    sta temp4
    lda #0
    adc #>($4000+23*40)
    sta temp4+1

    lda dof_matrix
    ldy #0
    sta (temp4),y
    lda dof_matrix+1
    ldy #1
    sta (temp4),y
    lda dof_matrix+2
    ldy #40
    sta (temp4),y
    lda dof_matrix+3
    ldy #41
    sta (temp4),y

    ; color-RAM: top-left AND bottom-left both draw "11"-coded pixels in
    ; all 3 real icons (x1/x10/x5, verified by checking every byte, not
    ; assumed) - top-right/bottom-right never do. The previous "only
    ; top-left needs it" comment was true only by accident for x1's own
    ; shape and left bottom-left's color-RAM byte unset/stale, which is
    ; what caused x10/x5's "B" (blue) rows to render as plain magenta
    ; partway down - the flag body's real blue accent lives in exactly
    ; the rows that need this second write.
    lda temp1
    clc
    adc #<($D800+23*40)
    sta temp2
    lda #0
    adc #>($D800+23*40)
    sta temp2+1
    lda dof_colorram
    ldy #0
    sta (temp2),y

    lda temp2
    clc
    adc #40
    sta temp2
    lda temp2+1
    adc #0
    sta temp2+1
    lda dof_colorram
    ldy #0
    sta (temp2),y
    rts

; erase_flag_cell: A = starting column of a 2-cell-wide flag slot to
; blank. VIC-II multicolor bit-pairs of 00 always show the GLOBAL
; background color ($D021) regardless of screen-matrix/color-RAM
; content, so zeroing just the bitmap bytes is a complete erase - no
; need to also touch matrix/color-RAM (unlike draw_flag_generic).
erase_flag_cell:
    sta temp1
    asl a
    asl a
    asl a
    clc
    adc #<($6000+23*40*8)
    sta temp3
    lda #0
    adc #>($6000+23*40*8)
    sta temp3+1
    lda #0
    ldy #0
efc_top:
    sta (temp3),y
    iny
    cpy #16
    bne efc_top

    lda temp3
    clc
    adc #<320
    sta temp3
    lda temp3+1
    adc #>320
    sta temp3+1
    lda #0
    ldy #0
efc_bottom:
    sta (temp3),y
    iny
    cpy #16
    bne efc_bottom
    rts

; --- Lives icon, bottom-right corner - decoded from FLAGS.asm's
; shipgra/liveson, NOT the flags above (those are the level number - see
; above) and not the main ship graphic either (that's a different, much
; bigger block - see ship_bitmap). liveson plots shipgra (29 bytes,
; single buffer - only 1 cell-row tall, unlike the 2-row flag) directly:
; "LDY#28 / LDA shipgra,Y:EOR(addres),Y:STA(addres),Y:DEY:BPL" - Y
; indexes shipgra AND the target offset identically, so (unlike the main
; ship's dual-buffer sprite routine) there's no inversion trick here and
; this decodes in direct, non-flipped order. 4 BBC byte-columns (Y0-7,
; 8-15, 16-23, 24-31, the last only 5 bytes long - untouched scanlines
; default to background) = 2 C64 cells wide, 1 tall. Reduces to the same
; white/yellow/cyan palette the main ship uses (its own top color
; frequencies - white 11, cyan 9, yellow 7 - happen to match exactly),
; so it reuses SHIP_MATRIX_BYTE/SHIP_COLORRAM_BYTE rather than defining
; its own. liveson draws these right-to-left (addres -= 32 per icon, one
; per remaining life) - matched here by stepping the column left by 2
; each time, starting from the right edge.
;
; Least certain of the graphics decoded this session: liveson is the
; only single-buffer (not dual-buffer, not the simple direct one-column
; plot bombgra uses) routine of the three, so if this doesn't look right
; in VICE, the buffer/scanline convention here is the first thing to
; re-check.
LIVES_ROW = 23
LIVES_RIGHT_COL = 38

lives_count:
 .byte 3
lives_out:                       ; set by ship_crash when the ship lost was the last one
 .byte 0
xlife_given:                     ; the 20000-point extra life has been awarded (ROUT3's extra_life_flag)
 .byte 0

; check_xlife: ROUT3.asm - an extra ship the first time the score reaches 20000. Called from the game loop, not from
; add_score, so the lives icons are never redrawn from inside an alien's explosion.
check_xlife:
    lda xlife_given
    bne cx_rts
    lda score_digits+3
    cmp #2
    bcc cx_rts
    inc xlife_given
    inc lives_count
    jsr draw_lives_icons
    lda #SFX_XLIFE
    jmp sfx_play
cx_rts:
    rts

; Tip-on-top, position confirmed correct, kept - just the tip's own 3
; rows internally reversed (the wide foot was at the very top with the
; narrow stem below it, backwards; now the stem tapers away from the
; body at the top and the foot sits against the body, same 3 rows, same
; place, just reordered).
lives_bitmap_left:
 .byte $03,$01,$0b,$48,$5a,$5f,$5f,$cf
lives_bitmap_right:
 .byte $00,$00,$80,$84,$94,$d4,$d4,$cc

; draw_lives_icons: draws lives_count (0-8ish) icons right to left from
; LIVES_RIGHT_COL, 2 cells apart.
draw_lives_icons:
    lda lives_count
    beq dli_done
    sta length              ; length = remaining count (scratch)
    lda #LIVES_RIGHT_COL
    sta temp1                ; temp1 = column (scratch) - draw_one_lifeicon
                              ; also uses temp1; save/restore across the call
dli_loop:
    lda temp1
    pha
    jsr draw_one_lifeicon
    pla
    sec
    sbc #2
    sta temp1
    dec length
    bne dli_loop
dli_done:
    rts

; draw_one_lifeicon: A = starting column of a 2-cell-wide life icon at
; the fixed LIVES_ROW.
draw_one_lifeicon:
    sta temp1

    ; col*8 as a proper 16-bit value - unlike draw_one_flag (col capped
    ; at 16, safe as a single byte), this is called with columns up to
    ; LIVES_RIGHT_COL=38, and 38*8=304 overflows a byte: the single-byte
    ; version silently dropped the carry, which is why the icons were
    ; landing at the wrong address entirely (not just off by a bit).
    lda temp1
    sta temp3
    lda #0
    sta temp3+1
    asl temp3
    rol temp3+1
    asl temp3
    rol temp3+1
    asl temp3
    rol temp3+1              ; temp3(word) = col * 8
    lda temp3
    clc
    adc #<($6000+LIVES_ROW*40*8)
    sta temp3
    lda temp3+1
    adc #>($6000+LIVES_ROW*40*8)
    sta temp3+1
    ldy #0
dol_left:
    lda lives_bitmap_left,y
    sta (temp3),y
    iny
    cpy #8
    bne dol_left

    ; right cell is exactly 8 bytes after the left cell - temp3 is
    ; already a correct full word here, so this add can't overflow the
    ; way the from-scratch column computation did above.
    lda temp3
    clc
    adc #8
    sta temp3
    lda temp3+1
    adc #0
    sta temp3+1
    ldy #0
dol_right:
    lda lives_bitmap_right,y
    sta (temp3),y
    iny
    cpy #8
    bne dol_right

    lda temp1
    clc
    adc #<($4000+LIVES_ROW*40)
    sta temp4
    lda #0
    adc #>($4000+LIVES_ROW*40)
    sta temp4+1
    lda #SHIP_MATRIX_BYTE
    ldy #0
    sta (temp4),y
    ldy #1
    sta (temp4),y

    lda temp1
    clc
    adc #<($D800+LIVES_ROW*40)
    sta temp2
    lda #0
    adc #>($D800+LIVES_ROW*40)
    sta temp2+1
    lda #SHIP_COLORRAM_BYTE
    ldy #0
    sta (temp2),y
    ldy #1
    sta (temp2),y
    rts

; clear_one_lifeicon: A = starting column of a 2-cell-wide life icon,
; reset to plain star-field background - same addressing as
; draw_one_lifeicon, just background values instead of the graphic.
; draw_lives_icons only ever draws lives_count icons from LIVES_RIGHT_COL
; leftward, so a life lost only ever needs the ONE icon that just fell
; off the drawn range cleared (see redraw_lives_after_loss) - the
; opposite of draw_level_flags below, which only ever grows and so never
; needs clearing at all.
clear_one_lifeicon:
    sta temp1

    lda temp1
    sta temp3
    lda #0
    sta temp3+1
    asl temp3
    rol temp3+1
    asl temp3
    rol temp3+1
    asl temp3
    rol temp3+1              ; temp3(word) = col * 8
    lda temp3
    clc
    adc #<($6000+LIVES_ROW*40*8)
    sta temp3
    lda temp3+1
    adc #>($6000+LIVES_ROW*40*8)
    sta temp3+1

    lda #0
    ldy #0
col_left:
    sta (temp3),y
    iny
    cpy #8
    bne col_left

    lda temp3
    clc
    adc #8
    sta temp3
    lda temp3+1
    adc #0
    sta temp3+1
    lda #0
    ldy #0
col_right:
    sta (temp3),y
    iny
    cpy #8
    bne col_right

    lda temp1
    clc
    adc #<($4000+LIVES_ROW*40)
    sta temp4
    lda #0
    adc #>($4000+LIVES_ROW*40)
    sta temp4+1
    lda #$73
    ldy #0
    sta (temp4),y
    ldy #1
    sta (temp4),y

    lda temp1
    clc
    adc #<($D800+LIVES_ROW*40)
    sta temp2
    lda #0
    adc #>($D800+LIVES_ROW*40)
    sta temp2+1
    lda #4
    ldy #0
    sta (temp2),y
    ldy #1
    sta (temp2),y
    rts

; redraw_lives_after_loss: called right after lives_count has been
; decremented - blanks the one icon draw_lives_icons no longer draws.
; Icons are drawn right-to-left from LIVES_RIGHT_COL, 2 cells apart, so
; the icon at index lives_count (0-based from the right) is the one that
; just dropped out of range; its column is LIVES_RIGHT_COL - 2*lives_count
; using the POST-decrement count - this also correctly handles the
; last-life-lost case (lives_count=0 -> column = LIVES_RIGHT_COL, the
; icon that WAS the last one showing).
redraw_lives_after_loss:
    lda #LIVES_RIGHT_COL
    sec
    sbc lives_count
    sec
    sbc lives_count
    jsr clear_one_lifeicon
    rts

; draw_title_screen: the full title screen's text content (GALAFORCE
; letters, score bar, body text, KS indicator, level flags) - NOT stars
; (star_init is a separate call at each use site, since the high-score
; cycle re-inits stars fresh too rather than carrying the title's over)
; and NOT clear_screen (callers clear first). Factored out of exec so
; the title-wait/high-score/demo cycle (see title_wait_loop) can redraw
; the title after cycling back from the high-score screen, not just once
; at boot.
draw_title_screen:
    ; GALAFORCE, 3x2 cells/letter (double width, double height - see
    ; blit_title_char), red, rows 4-5. 9 letters x 3 cells = 27 cells;
    ; (40-27)/2 = 6 start col, centering it same as before. col*8 (max
    ; 30*8=240) still fits in one byte, and since $6500's low byte is 0,
    ; adding col*8 to it never carries - temp3's high byte stays $65.
    ldx #0
draw_title_loop:
    txa
    sta length            ; length = index (temporary)
    asl a                 ; A = index*2
    clc
    adc length             ; A = index*2 + index = index*3
    clc
    adc #6                  ; A = index*3 + 6
    sta length               ; length = col
    lda length
    asl a
    asl a
    asl a
    sta temp3              ; low byte = col*8
    lda #$65
    sta temp3+1
    lda length
    clc
    adc #<($4000+4*40)
    sta temp4
    lda #>($4000+4*40)
    adc #0
    sta temp4+1
    lda colour_title
    sta colour
    txa
    pha                    ; blit_title_char uses X as scratch - preserve
    lda title_letter_codes,x  ; our loop index across the call (X unchanged
    jsr blit_title_char        ; by txa/pha above, so ,x addressing here
    pla                          ; still uses the right index)
    tax
    inx
    cpx #9
    bne draw_title_loop

    jsr draw_score_bar
    jsr draw_body_text
    jsr draw_sound_indicator
    jsr draw_level_flags
    rts

; --- Score bar / body text: both just a list of (string, position,
; color) to print with print_bitmap_line, so both are driven off a
; small table instead of repeating the same 8-line "set 4 registers,
; call" block once per string (10 strings between the two of them).
; Positions measured from the reference screenshot directly (col =
; pixel_x/4/4 - /4 to reach true color-pixel units per the letter-width
; cross-check in print_bitmap_line's history, /4 again for cells), not
; carried over from the old per-letter-width assumptions.
;
; Each table is walked with plain ABSOLUTE,X addressing (X = running
; byte offset), not an indirect pointer: (zp),Y addressing needs the
; pointer IN zero page, and zero page is already full (see stardat's
; note in Master-c64.mak.asm) - a table-name-agnostic shared loop would
; need exactly that, so this is 2 small near-identical loops (one per
; table) instead of 1 shared one. X doesn't survive the jsr
; (print_bitmap_line uses it internally), so it's saved to a plain byte
; around the call rather than the stack, just to keep this readable.
dtt_saved_x:
 .byte 0

; --- Live scoring ---
; score_digits: unpacked decimal digits, index 0 = TENS place, index 1 =
; hundreds, index 2 = thousands, index 3 = ten-thousands. ROUT3.asm's own
; alien_score table is documented "divided by ten" - every alien's award
; is a multiple of ten, so there's no real units digit to track; it's
; just always displayed as a fixed trailing "0" (see score_glyphs below).
; Column layout: SCORE_VALUE_COL/HI_COL/HISCORE_COL below replace the
; original score_bar_table's tighter spacing (that had only a 1-char
; placeholder where the real 5-char field now goes).
score_digits:
 .byte 0,0,0,0,0,0         ; tens, hundreds, thousands, ten-thousands, hundred-thousands, millions
score_glyphs:
 .byte 38,38,38,38,38,38,0,$FF   ; the 7 digits of the score field, as glyph codes: millions down to the units, which is always a 0.
                             ; Leading zeros are blanks (38), not "0": the original draws a digit only when it
                             ; changes, so the field starts as a single 0 and 260 points reads "260" (checked on
                             ; the original running headless). Kept in sync with score_digits by score_rebuild.

SCORE_VALUE_COL = 9           ; the original's 7-digit field: pixels 36-77, so a score is right-aligned as it was
HI_COL          = 21
HISCORE_COL     = 26          ; the 7-digit high score, ending where the 5-digit one did

; --- Real high-score table (src/HIGH.asm) ---
; hs_score_digits: 8 rows x 4 bytes, same tens/hundreds/thousands/ten-
; thousands layout as score_digits above (a row IS a snapshot of
; score_digits at the moment it was inserted). hs_names: 8 rows x 10
; real glyph-code bytes (digit=value, letter=10+0-indexed position,
; space=38 - the real scheme from the font-code fix). Neither is reset
; by game_start/title_wait_loop (unlike score_digits) - real HIGH.asm
; never touches disk/tape, so the real table is just RAM that persists
; across games within one power-on session, which this matches by
; simply never clearing it after this initial load. hs_names' initial
; fill is space (38), NOT .res's default zero - glyph code 0 is the
; digit "0" (see score_glyphs' own comment above), so a zero-filled
; name would show as "0000000000", not blank.
hs_score_digits:                 ; DOWN.asm highval: 30000 25000 20000 15000 10000 5000 3000 1000 (6 digits a row, tens first)
 .byte 0,0,0,3,0,0
 .byte 0,0,5,2,0,0
 .byte 0,0,0,2,0,0
 .byte 0,0,5,1,0,0
 .byte 0,0,0,1,0,0
 .byte 0,0,5,0,0,0
 .byte 0,0,3,0,0,0
 .byte 0,0,1,0,0,0
hs_names:                        ; DOWN.asm highname: "SUPERIOR  " on every row
 .repeat 8
 .byte 28,30,25,14,27,18,24,27,38,38
 .endrepeat
; by ten" units) to add. Ripples a carry through score_digits like a
; plain 4-digit decimal counter (capping rather than wrapping if it ever
; overflows - out of display room, not a real game-breaking case), then
; rebuilds score_glyphs and redraws just that fixed-position/fixed-width
; field - no erase needed, unlike a moving object.
add_score:
    ldx #0
as_loop:
    clc
    adc score_digits,x
    cmp #10
    bcc as_store
    sbc #10                    ; (carry is set)
    sta score_digits,x
    lda #1                     ; carry into the next digit
    inx
    cpx #6
    bne as_loop
    jsr reset_score            ; add_to_score's "DEX:BPLaddscr2 / JMPreset_score_to_0": past the millions the score starts over
    jmp redraw_score
as_store:
    sta score_digits,x
    jsr score_rebuild
    jmp redraw_score

; reset_score: the score is 0 (a new game): digits and field.
reset_score:
    lda #0
    ldx #5
rs_zero:
    sta score_digits,x
    dex
    bpl rs_zero
    ; falls into score_rebuild

; score_rebuild: score_glyphs from score_digits - millions first, leading zeros blank, the units always a 0.
score_rebuild:
    ldx #5
    ldy #0
    lda #0
    sta sr_seen
sr_loop:
    lda score_digits,x
    bne sr_show
    lda sr_seen
    bne sr_zero
    lda #38
    bne sr_put
sr_zero:
    lda #0
    beq sr_put
sr_show:
    pha
    lda #1
    sta sr_seen
    pla
sr_put:
    sta score_glyphs,y
    iny
    dex
    bpl sr_loop
    lda #0
    sta score_glyphs,y         ; the units
    rts
sr_seen:
 .byte 0

; redraw_score: the score field after every change, at the same fixed cells every time.
; (what follows is the original comment on why the cells are cleared first)
; redraw_score: called by add_score every time the score changes, at the
; same fixed cells every time. print_bitmap_line only ever ORAs new
; glyph bits into the bitmap - correct for text drawn once, but wrong
; here: without clearing first, an old digit's bits stay set underneath
; whatever new digit gets drawn over it, forever - this is the actual
; cause of the score corruption seen during play (worst on the
; tens/hundreds digits since those change the most often, which matches
; what was reported). Clears all 8 cells (64 bitmap bytes) the 5-glyph
; field can ever occupy - SCORE_VALUE_COL and 7 more cells past it,
; matching print_bitmap_line's own 1.5-cells-per-glyph pitch for a
; 5-glyph string (see its header) - before every redraw, not just the
; first.
; redraw_score: the new score is drawn into score_buf and then copied over the field, so the old digits are never blanked on
; the screen first (a clear followed by a redraw flickered whenever the beam passed while it was between the two). Only the
; blocks whose digits changed are redrawn (see redraw_score_block): a kill usually changes one, and the whole field cost
; most of a frame.
redraw_score:
    ldx #0                   ; X = the block's first glyph: 0, 2, 4, 6 (millions+100k, 10k+1000s, 100s+10s, units)
rsb_loop:
    lda score_glyphs,x
    cmp score_shown,x
    bne rsb_draw
    cpx #6
    beq rsb_next             ; (the units block has one glyph)
    lda score_glyphs+1,x
    cmp score_shown+1,x
    beq rsb_next
rsb_draw:
    jsr redraw_score_block
rsb_next:
    inx
    inx
    cpx #8
    bcc rsb_loop
    rts

; redraw_score_block: X = the block's first glyph (0, 2, 4 or 6), kept. At the 6-pixel letter pitch two glyphs fill three
; cells exactly (the first at offset 0 in cells 0-1, the second at offset 2 in cells 1-2), so each pair of glyphs owns its
; own three cells and is drawn on its own; the units glyph owns the last two. No star eviction: stars never enter row 0
; (STARS.asm's is_row_protected).
redraw_score_block:
    stx rsb_x
    lda score_glyphs,x
    sta rsb_str
    sta score_shown,x
    ldy #16                  ; the units: one glyph, two cells
    cpx #6
    beq rsb_one
    lda score_glyphs+1,x
    sta rsb_str+1
    sta score_shown+1,x
    lda #$FF
    sta rsb_str+2
    ldy #24                  ; two glyphs, three cells
    bne rsb_len
rsb_one:
    lda #$FF
    sta rsb_str+1
rsb_len:
    sty rsb_n
    lda #0
rs_clear:
    dey
    sta score_buf,y
    bne rs_clear

    lda #<rsb_str
    sta temp2
    lda #>rsb_str
    sta temp2+1
    lda #<score_buf
    sta temp3
    lda #>score_buf
    sta temp3+1
    txa                      ; the block's first cell: glyph * 3 / 2 = 0, 3, 6, 9
    lsr a
    sta rsb_cell
    asl a
    adc rsb_cell             ; (carry clear: the lsr shifted out a 0)
    sta rsb_cell
    clc
    adc #<($4000+SCORE_VALUE_COL)
    sta temp4
    lda #>($4000+SCORE_VALUE_COL)
    adc #0
    sta temp4+1
    lda #7                   ; yellow, matches the old placeholder's color
    sta colour
    lda #1
    sta pbl_noevict
    jsr print_bitmap_line
    lda #0
    sta pbl_noevict
    lda rsb_cell             ; the block's bitmap address: $6000 + (SCORE_VALUE_COL + cell) * 8
    asl a
    asl a
    asl a                    ; (cell <= 9: no carry)
    adc #<($6000+SCORE_VALUE_COL*8)
    sta temp3
    lda #>($6000+SCORE_VALUE_COL*8)
    adc #0
    sta temp3+1
    ldy rsb_n
rs_copy:
    dey
    lda score_buf,y
    sta (temp3),y
    tya
    bne rs_copy
    ldx rsb_x
    rts
rsb_x:
 .byte 0
rsb_n:
 .byte 0
rsb_cell:
 .byte 0
rsb_str:
 .res 3
score_shown:                 ; the glyphs now on screen; $FE = unknown (clear_screen), so the next redraw draws every block
 .res 7, $FE
score_buf:
 .res 24
pbl_noevict:
 .byte 0

draw_score_bar:
    ldx #5                       ; HI shows the top of the high-score table (poke_hi_scr: leading zeros not drawn)
    ldy #0
    sty sr_seen
dsb_hi:
    lda hs_score_digits,x
    bne dsb_hi_show
    lda sr_seen
    bne dsb_hi_zero
    lda #38
    bne dsb_hi_put
dsb_hi_zero:
    lda #0
    beq dsb_hi_put
dsb_hi_show:
    pha
    lda #1
    sta sr_seen
    pla
dsb_hi_put:
    sta str_hiscore,y
    iny
    dex
    bpl dsb_hi
    lda #0
    sta str_hiscore,y            ; the units
    ldx #0
dsb_loop:
    lda score_bar_table,x
    sta temp2
    lda score_bar_table+1,x
    sta temp2+1
    lda score_bar_table+2,x
    sta temp3
    lda score_bar_table+3,x
    sta temp3+1
    lda score_bar_table+4,x
    sta temp4
    lda score_bar_table+5,x
    sta temp4+1
    lda score_bar_table+6,x
    sta colour
    stx dtt_saved_x
    jsr print_bitmap_line
    ldx dtt_saved_x
    txa
    clc
    adc #7
    tax
    cpx #(4*7)
    bne dsb_loop
    rts

draw_body_text:
    ldx #0
dbt_loop:
    lda body_text_table,x
    sta temp2
    lda body_text_table+1,x
    sta temp2+1
    lda body_text_table+2,x
    sta temp3
    lda body_text_table+3,x
    sta temp3+1
    lda body_text_table+4,x
    sta temp4
    lda body_text_table+5,x
    sta temp4+1
    lda body_text_table+6,x
    sta colour
    stx dtt_saved_x
    jsr print_bitmap_line
    ldx dtt_saved_x
    txa
    clc
    adc #7
    tax
    cpx #(6*7)
    bne dbt_loop
    rts

; draw_sound_indicator: the sound hint (S, or Q when the sound is off), title screen AND gameplay (the BBC shows its
; key/joystick and sound letters during play too - see display_key_joy_status; only the sound one is left).
draw_sound_indicator:
    ldx #0
dks_loop:
    lda sound_table,x
    sta temp2
    lda sound_table+1,x
    sta temp2+1
    lda sound_table+2,x
    sta temp3
    lda sound_table+3,x
    sta temp3+1
    lda sound_table+4,x
    sta temp4
    lda sound_table+5,x
    sta temp4+1
    lda sound_table+6,x
    sta colour
    stx dtt_saved_x
    jsr print_bitmap_line
    ldx dtt_saved_x
    txa
    clc
    adc #7
    tax
    cpx #(1*7)
    bne dks_loop
    rts

; --- Real high-score table (src/HIGH.asm's ahigh/gnam/pht) ---
;
; HS_TITLE_ROW/COL: "HIGH SCORES" heading, drawn once, static, same
; table-free approach the score bar/body text use for a one-off string.
; HS_ROW0/HS_ROW_STRIDE/HS_COL: 8 real table rows (not today's 5 - real
; ti7/ti10 both index 8 rows), 2 screen rows apart. Column/row numbers
; are a first pass, not measured against anything - check them
; alongside the rest of the HUD once this is actually on screen, same
; as every other position in this file that started as a first guess.
HS_TITLE_ROW = 3
HS_TITLE_COL = 12
HS_ROW0      = 6
HS_ROW_STRIDE = 2
HS_COL       = 4           ; the original's row starts at pixel 16 and is 21 glyphs wide

; hs_row_bitmap_lo/hi, hs_row_matrix_lo/hi: precomputed per-row
; destination addresses (8 entries, row X's screen row = HS_ROW0 +
; X*HS_ROW_STRIDE) - avoids a runtime row*40 multiply for something
; that never changes after assembly.
hs_row_bitmap_lo:
.repeat 8, I
 .byte <($6000+(HS_ROW0+I*HS_ROW_STRIDE)*320+HS_COL*8)
.endrepeat
hs_row_bitmap_hi:
.repeat 8, I
 .byte >($6000+(HS_ROW0+I*HS_ROW_STRIDE)*320+HS_COL*8)
.endrepeat
hs_row_matrix_lo:
.repeat 8, I
 .byte <($4000+(HS_ROW0+I*HS_ROW_STRIDE)*40+HS_COL)
.endrepeat
hs_row_matrix_hi:
.repeat 8, I
 .byte >($4000+(HS_ROW0+I*HS_ROW_STRIDE)*40+HS_COL)
.endrepeat

; hs_row_buf: one row's built glyph-code string, as HIGH.asm's zt lays it out - rank digit(1), space, the 7 digits of the
; score (leading zeros blank, the units a 0), two spaces, 10 name glyphs, $FF terminator (21 glyphs + terminator).
hs_row_buf:
 .res 22

; hs_seen_nonzero: scratch for hs_build_row's leading-zero-as-space
; suppression (real HIGH.asm's ah2/ph2/ph3) - reset per row, not
; persistent state.
hs_seen_nonzero:
 .byte 0
hbr_row:
 .byte 0
hbr_base:
 .byte 0

; hbr_emit_digit: A = a digit value (0-9) in. Real HIGH.asm shows a
; leading zero as a blank space rather than "0", stopping once any
; nonzero digit has been seen (hs_seen_nonzero) - after that every
; remaining digit, even a 0, shows literally. A fresh (never-beaten)
; row is therefore all spaces, not "0000000" - looks like an empty
; slot, which is the point.
hbr_emit_digit:
    cmp #0
    bne hed_nonzero
    lda hs_seen_nonzero
    bne hed_zero_show
    lda #38
    rts
hed_zero_show:
    lda #0
    rts
hed_nonzero:
    pha
    lda #1
    sta hs_seen_nonzero
    pla
    rts

; hs_build_row: A = row (0-7). Fills hs_row_buf with that row's real
; glyph-code string, freshly built from hs_score_digits/hs_names each
; call (same approach redraw_score already uses for the live score) -
; matching score_digits' own tens/hundreds/thousands/ten-thousands
; layout (index 3 is most significant, shown first). Clobbers X/Y.
hs_build_row:
    sta hbr_row
    clc
    adc #1
    sta hs_row_buf                ; rank digit 1-8
    lda #38
    sta hs_row_buf+1               ; space

    lda hbr_row                    ; row * 6 = the row's first digit in hs_score_digits
    asl a
    sta hbr_base
    asl a
    clc
    adc hbr_base
    clc
    adc #5                         ; its most significant digit (the millions)
    sta hbr_base

    lda #0
    sta hs_seen_nonzero
    ldx #0
hbr_dig:
    ldy hbr_base
    lda hs_score_digits,y
    jsr hbr_emit_digit
    sta hs_row_buf+2,x
    dec hbr_base
    inx
    cpx #6
    bne hbr_dig

    lda #0                          ; the units digit, through the same leading-zero rule (HIGH.asm's ph2/ph3), so an
    jsr hbr_emit_digit              ; empty row is blank
    sta hs_row_buf+8
    lda #38
    sta hs_row_buf+9                ; two spaces before the name
    sta hs_row_buf+10

    lda hbr_row
    jsr hs_name_row_offset
    tay
    ldx #0
hbr_name_loop:
    lda hs_names,y
    sta hs_row_buf+11,x
    iny
    inx
    cpx #10
    bne hbr_name_loop

    lda #$FF
    sta hs_row_buf+21
    rts

; hs_name_row_offset: A = row (0-7) in, returns A = row*10 (byte offset
; into hs_names). Clobbers temp1.
hs_name_row_offset:
    sta temp1
    asl a
    asl a
    asl a
    clc
    adc temp1
    clc
    adc temp1
    rts

hdr_saved_x:
 .byte 0

; hs_draw_row: X = row (0-7). Clears that row's full 27-cell span (18
; glyphs at 1.5 cells each, the fixed maximum width this string can
; ever reach) before drawing - needed because this row gets redrawn
; with different NAME content as the player types (see hs_enter_name),
; and print_bitmap_line only ever ORAs new glyph bits in (same reason
; redraw_score clears the score field before every redraw). Screen-
; matrix needs no clear - print_bitmap_line overwrites it outright
; (STA, not ORA) per character already.
hs_draw_row:
    stx hdr_saved_x
    lda hs_row_bitmap_lo,x
    sta temp3
    lda hs_row_bitmap_hi,x
    sta temp3+1
    ldy #0
    lda #0
hdr_clear_loop:
    sta (temp3),y
    iny
    bne hdr_clear_loop           ; 256 bytes: the row's 32 cells

    ldx hdr_saved_x
    txa
    jsr hs_build_row
    ldx hdr_saved_x

    lda #<hs_row_buf
    sta temp2
    lda #>hs_row_buf
    sta temp2+1
    lda hs_row_bitmap_lo,x
    sta temp3
    lda hs_row_bitmap_hi,x
    sta temp3+1
    lda hs_row_matrix_lo,x
    sta temp4
    lda hs_row_matrix_hi,x
    sta temp4+1
    lda #3                        ; cyan, matches the old placeholder
    sta colour
    jmp print_bitmap_line

; draw_high_score_table: real HIGH.asm's pht - the "HIGH SCORES"
; heading (static, drawn once) then all 8 real rows, each freshly built
; from hs_score_digits/hs_names (not fixed compile-time strings like
; the old placeholder). Callers clear_screen first, same convention as
; draw_title_screen.
draw_high_score_table:
    lda #<str_hs_title
    sta temp2
    lda #>str_hs_title
    sta temp2+1
    lda #<($6000+(HS_TITLE_ROW*40+HS_TITLE_COL)*8)
    sta temp3
    lda #>($6000+(HS_TITLE_ROW*40+HS_TITLE_COL)*8)
    sta temp3+1
    lda #<($4000+HS_TITLE_ROW*40+HS_TITLE_COL)
    sta temp4
    lda #>($4000+HS_TITLE_ROW*40+HS_TITLE_COL)
    sta temp4+1
    lda #7
    sta colour
    jsr print_bitmap_line

    ldx #0
dhs_loop:
    jsr hs_draw_row
    ldx hdr_saved_x
    inx
    cpx #8
    bne dhs_loop
    rts

; hs_cmp_result: scratch for hs_compare_row.
hs_cmp_result:
 .byte 0
hcr_tmp:
 .byte 0

; hs_compare_row: Y = row (0-7) in, preserved on exit. Sets
; hs_cmp_result=1 if the live score_digits is STRICTLY greater than
; hs_score_digits[Y] (a 4-byte compare, most-significant index (3)
; first, matching score_digits' own layout), else 0.
hs_compare_row:
    tya
    pha
    asl a                        ; row * 6
    sta hcr_tmp
    asl a
    clc
    adc hcr_tmp
    clc
    adc #<hs_score_digits
    sta temp2
    lda #>hs_score_digits
    adc #0
    sta temp2+1
    lda #0
    sta hs_cmp_result
    ldy #5
hcr_loop:
    lda score_digits,y
    cmp (temp2),y
    beq hcr_next
    bcc hcr_done
    lda #1
    sta hs_cmp_result
    bne hcr_done
hcr_next:
    dey
    bpl hcr_loop
hcr_done:
    pla
    tay
    rts

hti_insert_row:
 .byte 0
hti_src_off:
 .byte 0
hti_dst_off:
 .byte 0
hti_copy_count:
 .byte 0

; hs_try_insert: real HIGH.asm's ahigh. Skipped entirely in demo mode -
; matches real ahigh's own "BITdemo_flag:BMIahdem" check (a demo game
; never qualifies), but as "demo_flag != 0" (bne), not BMI/negative:
; this port's demo_flag is a plain 0/1 flag (see start_demo/
; manual_game_start), not the real source's 0/&FF - every OTHER
; demo_flag check in this file already uses beq/bne, not bmi/bpl, for
; the same reason (see process_demo/demo_process_fire/
; handle_ship_input above). Getting this wrong would let a demo game's
; death try to run name entry - which demo never provides keystrokes
; for - hanging the attract-mode loop indefinitely on the very first
; demo game that scores any points against an empty table.
;
; Otherwise walks the table top to bottom for the first row the just-
; finished score beats, shifts every row from there down by one (real
; ah6/ah7's block-shift), writes the new score into the freed row,
; blanks its name, and runs name entry there. If the score doesn't beat
; any row, does nothing - matches ahigh only running gnam/pht on an
; actual insertion.
; hs_qualifies: A <> 0 (and Z clear) if the score just made would go into the table.
hs_qualifies:
    ldy #0
hq_loop:
    jsr hs_compare_row
    lda hs_cmp_result
    bne hq_yes
    iny
    cpy #8
    bne hq_loop
    lda #0
hq_yes:
    rts

hs_try_insert:
    lda demo_flag
    bne hti_none
    ldy #0
hti_loop:
    jsr hs_compare_row
    lda hs_cmp_result
    bne hti_insert
    iny
    cpy #8
    bne hti_loop
hti_none:
    rts

hti_insert:
    sty hti_insert_row
    ldx #6
hti_shift_loop:
    cpx #$FF                     ; X wraps 0 -> $FF when the new score goes in at row 0 - the unsigned
    beq hti_shift_done           ; compare below never sees that as "below the insert row", so without this
    cpx hti_insert_row           ; the loop ran forever (and trashed memory): a hang on the first high score
    bcc hti_shift_done

    txa                          ; 6-byte score row: src=X*6, dst=src+6
    asl a
    sta hti_src_off
    asl a
    clc
    adc hti_src_off
    sta hti_src_off
    clc
    adc #6
    sta hti_dst_off
    lda #6
    sta hti_copy_count
hti_ss_loop:
    ldy hti_src_off
    lda hs_score_digits,y
    ldy hti_dst_off
    sta hs_score_digits,y
    inc hti_src_off
    inc hti_dst_off
    dec hti_copy_count
    bne hti_ss_loop

    txa                          ; 10-byte name row: src=X*10, dst=src+10
    jsr hs_name_row_offset
    sta hti_src_off
    clc
    adc #10
    sta hti_dst_off
    lda #10
    sta hti_copy_count
hti_sn_loop:
    ldy hti_src_off
    lda hs_names,y
    ldy hti_dst_off
    sta hs_names,y
    inc hti_src_off
    inc hti_dst_off
    dec hti_copy_count
    bne hti_sn_loop

    dex
    jmp hti_shift_loop

hti_shift_done:
    lda hti_insert_row
    asl a
    sta hti_src_off
    asl a
    clc
    adc hti_src_off
    tay
    ldx #0
hti_put:
    lda score_digits,x
    sta hs_score_digits,y
    iny
    inx
    cpx #6
    bne hti_put

    lda hti_insert_row
    jsr hs_name_row_offset
    sta hti_dst_off
    lda #10
    sta hti_copy_count
hti_blank_loop:
    ldy hti_dst_off
    lda #38
    sta hs_names,y
    inc hti_dst_off
    dec hti_copy_count
    bne hti_blank_loop

    ldx hti_insert_row
    jsr hs_enter_name
    rts

; hsk_col_mask: CIA1 $DC00 column-select masks, same convention as
; check_return_key/check_space_key/check_pause_key/handle_ship_input
; above (clear one bit to select that column, then read $DC01's row
; bits - 0=pressed).
hsk_col_mask:
 .byte $FE,$FD,$FB,$F7,$EF,$DF,$BF,$7F

; key_glyph_table: standard C64 keyboard matrix position (col*8+row) ->
; real glyph code (digit=value, letter=10+0-indexed position, space=38
; - the scheme from the font-code fix), or a sentinel: $FD=DEL/INST
; (backspace), $FE=RETURN (finish), $FC=a key the name does not take (the bell),
; $FF=SHIFT, CTRL, C= and RUN/STOP (no character on the BBC either: ignored). Matrix
; layout cross-checked against this file's own existing key checks:
; col0/row1=RETURN (check_return_key), col7/row4=SPACE (check_start_key),
; col5/row1=P (check_pause_key) all agree with the table below.
key_glyph_table:
 .byte $FD,$FE,$FC,$FC,$FC,$FC,$FC,$FC   ; col0: DEL,RETURN,CRSR_R,F7,F1,F3,F5,CRSR_D
 .byte 3,32,10,4,35,28,14,$FF             ; col1: 3,W,A,4,Z,S,E,SHIFT
 .byte 5,27,13,6,12,15,29,33              ; col2: 5,R,D,6,C,F,T,X
 .byte 7,34,16,8,11,17,30,31              ; col3: 7,Y,G,8,B,H,U,V
 .byte 9,18,19,0,22,20,24,23              ; col4: 9,I,J,0,M,K,O,N
 .byte $FC,25,21,$FC,$FC,$FC,$FC,$FC      ; col5: +,P,L,-,.,:,@,,
 .byte $FC,$FC,$FC,$FC,$FF,$FC,$FC,$FC    ; col6: POUND,*,;,HOME,SHIFT,=,UP,/
 .byte 1,$FC,$FF,2,38,$FF,26,$FF          ; col7: 1,LEFT,CTRL,2,SPACE,C=,Q,RUNSTOP

hs_last_key:
 .byte $FF
hsk_found_pos:
 .byte 0

; hs_scan_key: returns A = a real glyph code, $FE (RETURN) or $FD (DEL)
; if a NEW key press is detected this call (edge-triggered against
; hs_last_key, the same debounce idea fire_key_prev etc. already use,
; just tracking a matrix position instead of one fixed key), else
; A=$FF. Only the first held key found (scanning columns 0-7, rows 0-7
; within each) is reported - fine for name entry, where one key at a
; time is the normal case.
hs_scan_key:
    ldx #0
hsk_col_loop:
    lda hsk_col_mask,x
    sta $DC00
    lda $DC01
    ldy #0
hsk_row_loop:
    lsr a
    bcs hsk_row_next
    txa
    asl a
    asl a
    asl a
    sta hsk_found_pos
    tya
    clc
    adc hsk_found_pos
    sta hsk_found_pos
    jmp hsk_check_edge
hsk_row_next:
    iny
    cpy #8
    bne hsk_row_loop
    inx
    cpx #8
    bne hsk_col_loop

    lda #$FF
    sta hs_last_key
    rts

hsk_check_edge:
    lda hsk_found_pos
    cmp hs_last_key
    beq hsk_no_new
    sta hs_last_key
    tax
    lda key_glyph_table,x
    rts
hsk_no_new:
    lda #$FF
    rts

hs_enter_row:
 .byte 0
hs_name_cursor:
 .byte 0

; hs_store_name_char: A = glyph to store. Writes it to hs_names at
; (hs_enter_row, hs_name_cursor) - does NOT move the cursor itself
; (hs_enter_name does that, since backspace also uses this to blank a
; slot without advancing).
hs_store_name_char:
    pha
    lda hs_enter_row
    jsr hs_name_row_offset
    clc
    adc hs_name_cursor
    tay
    pla
    sta hs_names,y
    rts

; hs_enter_name: real HIGH.asm's gnam. X = row (0-7) to fill (already
; blanked to spaces by hs_try_insert). Live letter-by-letter entry -
; A-Z/0-9/space accepted up to 10 characters, DEL steps back and blanks
; the erased slot, RETURN finishes (gnam: "CMP#&D:BEQgn2" comes first, so an empty name, all spaces, is accepted).
; The bell (gn3: "LDA#7:JSROSWRCH") sounds for any other key, a letter typed
; when the 10 are used, and DEL with nothing to delete. Redraws just this one row
; (hs_draw_row) after each accepted change, not the whole table.
hs_enter_name:
    stx hs_enter_row
    jsr show_name_prompt
    lda #0
    sta hs_name_cursor
    lda #$FF
    sta hs_last_key
    jsr hs_scan_key              ; a key still held from the game (RETURN is the fire key) is not a new press: gnam
                                 ; flushes the keyboard buffer first ("LDA#21:LDX#0:JSRosbyte")

hen_loop:
    jsr movestars
    lda #250
hen_wait_raster:
    cmp $D012
    bne hen_wait_raster

    jsr hs_scan_key
    cmp #$FF
    beq hen_loop
    cmp #$FE
    beq hen_finish_check
    cmp #$FD
    beq hen_backspace
    cmp #$FC
    beq hen_beep

    ldy hs_name_cursor
    cpy #10
    bcs hen_beep
    jsr hs_store_name_char
    inc hs_name_cursor
    ldx hs_enter_row
    jsr hs_draw_row
    jmp hen_loop

hen_finish_check:
    ldx #0
    jsr txt_hide                 ; the prompt goes
    rts

hen_beep:
    lda #SFX_BELL
    jsr sfx_play
    jmp hen_loop

hen_backspace:
    lda hs_name_cursor
    beq hen_beep
    dec hs_name_cursor
    lda #38
    jsr hs_store_name_char
    ldx hs_enter_row
    jsr hs_draw_row
    jmp hen_loop

score_bar_table:
    .word str_scr,      $6000+3*8,               $4000+3
    .byte 4                                              ; magenta
    .word score_glyphs, $6000+SCORE_VALUE_COL*8,  $4000+SCORE_VALUE_COL
    .byte 7                                              ; yellow
    .word str_hi,       $6000+HI_COL*8,           $4000+HI_COL
    .byte 4
    .word str_hiscore,  $6000+HISCORE_COL*8,      $4000+HISCORE_COL
    .byte 7

body_text_table:
    .word str_bykevin,  $6000+(6*40+8)*8,   $4000+6*40+8
    .byte 3                                              ; cyan
    .word str_c64port,  $6000+(8*40+12)*8,  $4000+8*40+12  ; this port's credit (too wide for one line in this font)
    .byte 3
    .word str_radrest,  $6000+(9*40+9)*8,   $4000+9*40+9
    .byte 3
    .word str_press,    $6000+(16*40+6)*8,  $4000+16*40+6
    .byte 5                                              ; green
    .word str_toplay,   $6000+(18*40+15)*8, $4000+18*40+15
    .byte 5
    .word str_superior, $6000+(21*40+7)*8,  $4000+21*40+7
    .byte 4                                              ; magenta

sound_table:
    .word str_s,        $6000+(24*40+37)*8, $4000+24*40+37
    .byte 2                                              ; red

; Flag icon shifted down 2 scanlines from the unclipped 16-row design (top
; two scanlines of the top cell go blank; the bottom two scanlines of the
; bare pole - which is a uniform repeat of the same pole byte - simply fall
; off the bottom of row 24, the last visible screen row, so the screen edge
; does the cropping instead of an arbitrary byte count).
flag_top_left:
    .byte $00,$00,$20,$24,$25,$27,$27,$27
flag_top_right:
    .byte $00,$00,$00,$00,$00,$80,$A0,$A8
flag_bottom_left:
    .byte $27,$27,$25,$24,$20,$20,$20,$20
flag_bottom_right:
    .byte $A0,$80,$00,$00,$00,$00,$00,$00

; flag10_*/flag5_*: real data, decoded from FLAGS.asm's own flaggra
; blocks 0/1 (x10/x5) via an exact instruction-by-instruction trace of
; flagson's byte-to-scanline-to-buffer mapping (which mixes flaggra-
; sourced bytes with literal constants - not the same simple layout as
; the alien/ship dual-buffer sprites) - verified by re-deriving the x1
; block (below) the same way and confirming it reproduces the real,
; already-shipped flag_top_left/etc bytes exactly, byte for byte.
flag10_top_left:
    .byte $00,$00,$20,$25,$25,$2D,$2D,$2D
flag10_top_right:
    .byte $00,$00,$00,$80,$A8,$56,$66,$66
flag10_bottom_left:
    .byte $2D,$2D,$25,$25,$20,$20,$20,$20
flag10_bottom_right:
    .byte $66,$56,$A8,$80,$00,$00,$00,$00

flag5_top_left:
    .byte $00,$00,$20,$25,$25,$27,$27,$27
flag5_top_right:
    .byte $00,$00,$00,$00,$80,$60,$A8,$68
flag5_bottom_left:
    .byte $25,$27,$25,$25,$20,$20,$20,$20
flag5_bottom_right:
    .byte $68,$60,$80,$00,$00,$00,$00,$00

; print_bitmap_line: prints a $FF-terminated string of glyph codes (see
; the letter/digit code scheme above str_scr below) as MULTICOLOR bitmap
; glyphs at true BBC letter pitch (measured from the reference: gap is
; ~25% of glyph width, i.e. ~1 color-pixel for a 5-wide glyph - not the
; 3-pixel gap a naive 2-full-cells-per-letter layout gives). temp2 =
; source string ptr, temp3 = dest bitmap ptr (the cell containing this
; letter's first color-pixel), temp4 = matching dest screen-matrix ptr,
; colour = plain 0-15 foreground value.
;
; A 6-color-pixel advance for a 5-wide glyph (1px gap) doesn't land on
; cell boundaries (cells are 4 color-pixels wide), so consecutive
; letters alternate which color-pixel offset they start at within a
; cell - 0, then 2, then 0, then 2... (6 mod 4 = 2). At offset 2, a
; letter's first 2 color-pixels land in the SAME cell the previous
; letter's last color-pixel used, so that shared cell's byte is built
; from both letters' contributions via ORA, not overwritten via STA -
; each letter only ever sets new bits (background is 0), never clears
; the other's. temp1 tracks the alternating state (0/1) across the
; whole string, reset to 0 (offset 0) at the start of each call.
; print_bitmap_line_off2: the same, but the first letter starts 2 pixels into its cell (for a BBC byte column that is odd).
print_bitmap_line_off2:
    lda #1
    sta temp1
    jmp pbl_char
print_bitmap_line:
    lda #0
    sta temp1            ; 0 = next letter at offset 0, 1 = offset 2
pbl_char:
    ldy #0
    lda (temp2),y
    cmp #$FF
    bne pbl_not_done
    jmp pbl_done
pbl_not_done:
    tax                  ; X = glyph code
    lda #0
    sta screen+1
    txa
    asl a
    rol screen+1
    asl a
    rol screen+1
    asl a
    rol screen+1
    clc
    adc #<spfont
    sta screen
    lda screen+1
    adc #>spfont
    sta screen+1

    ; Evict any star from the 2 cells this letter is about to ORA bits
    ; into (temp3 = current cell, temp3+8 = next cell - see the file
    ; header above on why letters ORA rather than overwrite). Text is
    ; drawn with ORA, never erased/reset the way a moving object is, so
    ; without this a star wandering through (stars cover the whole
    ; screen, including the HUD rows - see STARS.asm's own header) would
    ; get an odd bit permanently ORA'd into the letter every time it
    ; happened to be there, which is what was making repeated digits
    ; (e.g. the score's "00000") look different from each other instead
    ; of identical. A star evicted here stays hidden until the next
    ; clear_screen (text never moves away to naturally uncover it, same
    ; as a fixed HUD element) - see clear_screen's own star_hidden reset.
    lda temp3
    sta sce_range_lo
    lda temp3+1
    sta sce_range_hi
    lda pbl_noevict      ; (redraw_score has evicted its whole field already and draws off screen)
    bne pbl_no_evict
    lda #16
    sta sce_range_len
    jsr star_evict_range
pbl_no_evict:

    lda temp1
    bne pbl_offset2

    lda #0
    sta length
pbl_rowloop0:
    ldy length
    lda (screen),y
    lsr a
    lsr a
    lsr a
    tax
    lda LEFT_TABLE,x
    pha
    lda RIGHT_TABLE,x
    tax                  ; X = right-byte result
    ldy length
    pla                  ; A = left-byte result
    ora (temp3),y
    sta (temp3),y
    lda length
    clc
    adc #8
    tay
    txa
    ora (temp3),y
    sta (temp3),y
    inc length
    lda length
    cmp #8
    bne pbl_rowloop0
    jmp pbl_after_rows

pbl_offset2:
    lda #0
    sta length
pbl_rowloop2:
    ldy length
    lda (screen),y
    lsr a
    lsr a
    lsr a
    tax
    lda LEFT_TABLE_2,x
    pha
    lda RIGHT_TABLE_2,x
    tax
    ldy length
    pla
    ora (temp3),y
    sta (temp3),y
    lda length
    clc
    adc #8
    tay
    txa
    ora (temp3),y
    sta (temp3),y
    inc length
    lda length
    cmp #8
    bne pbl_rowloop2

pbl_after_rows:
    lda colour
    ldy #0
    sta (temp4),y
    iny
    sta (temp4),y

    inc temp2
    bne pbl_src_ok
    inc temp2+1
pbl_src_ok:
    lda temp1
    bne pbl_was_offset2

    ; was offset 0 -> next letter shares our 2nd cell (offset 2);
    ; advance by 1 cell only
    clc
    lda temp3
    adc #8
    sta temp3
    lda temp3+1
    adc #0
    sta temp3+1
    clc
    lda temp4
    adc #1
    sta temp4
    lda temp4+1
    adc #0
    sta temp4+1
    lda #1
    sta temp1
    jmp pbl_char

pbl_was_offset2:
    ; next letter starts fresh (offset 0); advance past both our cells
    clc
    lda temp3
    adc #16
    sta temp3
    lda temp3+1
    adc #0
    sta temp3+1
    clc
    lda temp4
    adc #2
    sta temp4
    lda temp4+1
    adc #0
    sta temp4+1
    lda #0
    sta temp1
    jmp pbl_char

pbl_done:
    rts

; blit_title_char: like print_bitmap_line's per-character work, but for
; one 3x2-cell (double-width AND double-height) title letter - double
; width because a letter doubled in height only, not width, would be
; distorted (tall and thin) rather than uniformly bigger. A = spfont
; glyph code, temp3 = dest bitmap TOP-LEFT cell ptr, temp4 = dest
; screen-matrix TOP-LEFT cell ptr, colour = plain 0-15 foreground value.
; Each source row maps via TITLE_B0/B1/B2 (each of the glyph's 5 real
; columns doubled to 2 color-pixels, matching the 2x vertical doubling -
; 10 color-pixels of glyph + a 2-pixel gap = 12 = exactly 3 cells, no
; remainder, so unlike body text this needs no sub-cell offset
; alternation). Each row's 3 bytes are written twice (rows 0-3 into the
; top cells, rows 4-7 into the bottom cells 320 bitmap-bytes / 40
; screen-matrix-bytes below - one screen row down). Leaves temp3/temp4
; pointing at the bottom-left cell on return; callers must recompute
; fresh for the next letter, not rely on them afterward.
blit_title_char:
    tax
    lda #0
    sta screen+1
    txa
    asl a
    rol screen+1
    asl a
    rol screen+1
    asl a
    rol screen+1
    clc
    adc #<spfont
    sta screen
    lda screen+1
    adc #>spfont
    sta screen+1

    lda colour
    ldy #0
    sta (temp4),y
    iny
    sta (temp4),y
    iny
    sta (temp4),y

    lda #0
    sta length
btc_top:
    ldy length
    lda (screen),y
    lsr a
    lsr a
    lsr a
    tax
    lda TITLE_B1,x
    pha
    lda TITLE_B0,x
    pha
    lda TITLE_B2,x
    tax                  ; X = B2 result
    lda length
    asl a
    tay                  ; Y = 2*length (cell 0)
    pla                  ; A = B0 result
    sta (temp3),y
    iny
    sta (temp3),y
    lda length
    asl a
    clc
    adc #8
    tay                  ; Y = 2*length+8 (cell 1)
    pla                  ; A = B1 result
    sta (temp3),y
    iny
    sta (temp3),y
    lda length
    asl a
    clc
    adc #16
    tay                  ; Y = 2*length+16 (cell 2)
    txa                  ; A = B2 result
    sta (temp3),y
    iny
    sta (temp3),y
    inc length
    lda length
    cmp #4
    bne btc_top

    ; advance to bottom cells (320 bitmap bytes / 40 screen-matrix bytes)
    clc
    lda temp3
    adc #$40
    sta temp3
    lda temp3+1
    adc #$01
    sta temp3+1
    clc
    lda temp4
    adc #40
    sta temp4
    lda temp4+1
    adc #0
    sta temp4+1

    lda colour
    ldy #0
    sta (temp4),y
    iny
    sta (temp4),y
    iny
    sta (temp4),y

    lda #4
    sta length
btc_bottom:
    ldy length
    lda (screen),y
    lsr a
    lsr a
    lsr a
    tax
    lda TITLE_B1,x
    pha
    lda TITLE_B0,x
    pha
    lda TITLE_B2,x
    tax                  ; X = B2 result
    lda length
    sec
    sbc #4
    asl a
    tay                  ; Y = 2*(length-4) (cell 0)
    pla                  ; A = B0 result
    sta (temp3),y
    iny
    sta (temp3),y
    lda length
    sec
    sbc #4
    asl a
    clc
    adc #8
    tay                  ; cell 1
    pla                  ; A = B1 result
    sta (temp3),y
    iny
    sta (temp3),y
    lda length
    sec
    sbc #4
    asl a
    clc
    adc #16
    tay                  ; cell 2
    txa                  ; A = B2 result
    sta (temp3),y
    iny
    sta (temp3),y
    inc length
    lda length
    cmp #8
    bne btc_bottom
    rts

; Glyph codes: the real BBC scheme (src/CHARP.asm's own DATA layout) -
; digit = digit value (0=0..9=9), letter = 10 + 0-indexed alphabet
; position (A=10..Z=35), . = 36, - = 37, space = 38, ( = 39, ) = 40.
; Each string ends with $FF. Where a real CHARP.asm string exists for
; the same text, its EQUB sequence is copied directly rather than
; recomputed.
str_scr:
    .byte 28,12,27,$FF                              ; SCR (CHARP.asm SCRtext)
str_hi:
    .byte 17,18,$FF                                 ; HI (CHARP.asm HItext)
str_hiscore:
    .byte 38,38,3,0,0,0,0,$FF                             ; the top high score, set by draw_score_bar (30000 at power-on)
str_bykevin:
    .byte 11,34,38,20,14,31,18,23,38,14,13,32,10,27,13,28,$FF   ; BY KEVIN EDWARDS (CHARP.asm myname)
str_c64port:
    .byte 12,6,4,38,25,24,27,29,38,11,34,$FF          ; C64 PORT BY
str_radrest:
    .byte 27,10,13,38,27,14,28,29,24,27,10,29,18,24,23,$FF ; RAD RESTORATION
str_press:
    .byte 25,27,14,28,28,38,28,25,10,12,14,38,24,27,38,15,18,27,14,$FF ; PRESS SPACE OR FIRE (CHARP.asm pressspace)
str_toplay:
    .byte 29,24,38,25,21,10,34,$FF                  ; TO PLAY (CHARP.asm pressspace2)
str_superior:
    .byte 28,30,25,14,27,18,24,27,38,28,24,15,29,32,10,27,14,$FF ; SUPERIOR SOFTWARE (CHARP.asm copyr)
str_s:
    .byte 28,$FF                                    ; S (CHARP.asm sound_letter)

; str_hs_title: the real HIGH SCORES table's static heading (real rows
; are built dynamically at draw time now - see hs_build_row).
str_hs_title:
    .byte 17,18,16,17,38,28,12,24,27,14,28,$FF        ; HIGH SCORES

; LEFT_TABLE/RIGHT_TABLE: indexed by a source glyph row's top 5 bits (its
; 5 real pixel columns, srcbyte>>3, giving an index 0-31), giving the
; left-half and right-half destination bytes for MULTICOLOR bitmap mode,
; for a letter starting at color-pixel offset 0 within its cell. Each of
; the 5 real source columns maps to exactly one 2-bit color-pixel (code
; 10 = screen-matrix low nibble = the text's foreground color; code 00 =
; background) at NATIVE width - no stretching. A cell holds 4 color-
; pixels (2 bits x 4 = 8 bits = the cell's 1 byte for that row): the left
; cell's 4 slots hold source columns 0-3, the right cell's first slot
; holds column 4, leaving that cell's last 3 slots for print_bitmap_line
; to fill with the NEXT letter (see LEFT_TABLE_2/RIGHT_TABLE_2 below) -
; true BBC letter spacing doesn't land on this table alone.
LEFT_TABLE:
    .byte $00,$00,$02,$02,$08,$08,$0A,$0A
    .byte $20,$20,$22,$22,$28,$28,$2A,$2A
    .byte $80,$80,$82,$82,$88,$88,$8A,$8A
    .byte $A0,$A0,$A2,$A2,$A8,$A8,$AA,$AA
RIGHT_TABLE:
    .byte $00,$80,$00,$80,$00,$80,$00,$80
    .byte $00,$80,$00,$80,$00,$80,$00,$80
    .byte $00,$80,$00,$80,$00,$80,$00,$80
    .byte $00,$80,$00,$80,$00,$80,$00,$80

; LEFT_TABLE_2/RIGHT_TABLE_2: same idea, for a letter starting at
; color-pixel offset 2 (the alternate case - see print_bitmap_line's
; comment on why offsets 0/2 alternate). LEFT_TABLE_2's slots 0-1 are
; always 0 (that cell's first 2 slots belong to the PREVIOUS letter,
; combined in via ORA, not this table) and source columns 0-1 land in
; its slots 2-3; RIGHT_TABLE_2 holds source columns 2-4 in slots 0-2,
; leaving slot 3 as this letter's 1-color-pixel trailing gap.
LEFT_TABLE_2:
    .byte $00,$00,$00,$00,$00,$00,$00,$00
    .byte $02,$02,$02,$02,$02,$02,$02,$02
    .byte $08,$08,$08,$08,$08,$08,$08,$08
    .byte $0A,$0A,$0A,$0A,$0A,$0A,$0A,$0A
RIGHT_TABLE_2:
    .byte $00,$08,$20,$28,$80,$88,$A0,$A8
    .byte $00,$08,$20,$28,$80,$88,$A0,$A8
    .byte $00,$08,$20,$28,$80,$88,$A0,$A8
    .byte $00,$08,$20,$28,$80,$88,$A0,$A8

; TITLE_B0/B1/B2: for the title only (blit_title_char). Same 5-bit source
; index as the tables above, but each of the 5 real columns is doubled
; to 2 color-pixels (not 1), matching the title's 2x vertical doubling -
; 10 color-pixels of glyph + a 2-pixel gap = 12 = exactly 3 cells' worth,
; one table per cell.
TITLE_B0:
    .byte $00,$00,$00,$00,$00,$00,$00,$00
    .byte $0A,$0A,$0A,$0A,$0A,$0A,$0A,$0A
    .byte $A0,$A0,$A0,$A0,$A0,$A0,$A0,$A0
    .byte $AA,$AA,$AA,$AA,$AA,$AA,$AA,$AA
TITLE_B1:
    .byte $00,$00,$0A,$0A,$A0,$A0,$AA,$AA
    .byte $00,$00,$0A,$0A,$A0,$A0,$AA,$AA
    .byte $00,$00,$0A,$0A,$A0,$A0,$AA,$AA
    .byte $00,$00,$0A,$0A,$A0,$A0,$AA,$AA
TITLE_B2:
    .byte $00,$A0,$00,$A0,$00,$A0,$00,$A0
    .byte $00,$A0,$00,$A0,$00,$A0,$00,$A0
    .byte $00,$A0,$00,$A0,$00,$A0,$00,$A0
    .byte $00,$A0,$00,$A0,$00,$A0,$00,$A0

; Real spfont glyph codes for GALAFORCE's 9 letters in order (letter code
; = 10 + 0-indexed alphabet position, A=10..Z=35; A repeats, drawn from
; the same code twice) - copied directly from CHARP.asm's galaforce EQUBs.
title_letter_codes:
    .byte 16,10,21,10,15,24,27,12,14 ; G A L A F O R C E
colour_title:
    .byte 2                          ; red
