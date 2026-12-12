# Changelog

Galaforce 1 C64 port, newest first. `make publish TAG=vX.Y.Z[-rcN]` uses the
`## vX.Y.Z[-rcN]` section below as the GitHub release notes, so add the section
(heading plus text) before publishing. Keep unreleased work under `## Unreleased`.

## Unreleased

- Restored two alien designs that did not make it into the original release: zones 6, 10 and 12, and zone 13, now have
  their own enemies instead of repeating another's shape. Paths, hit points and scores are unchanged.

## v1.0.0

First C64 release: Galaforce1-C64.zip holds a 1541 disk image (Galaforce1-C64.d64: the
loading screens, then the game; LOAD"*",8,1 then RUN), the game on its own
(Galaforce1-C64-game-only.prg) and README.md.

- The whole game from the BBC source: all 16 waves and their flight patterns, the swarm
  waves, alien bombs, scoring, extra life at 20000, the high-score table with name entry.
- The original's loading screens and instruction pages, made from the BBC disc.
- The title, high-score and demo cycle as the original runs it, with "ENTERING ZONE",
  the SATURN/BATTERY/TURBO messages, GAME OVER and the pause letter.
- The original's tunes and sound effects on the SID.
- Aliens are hardware sprites (a multiplexer); keyboard and joystick (port 2) both work.

### Known issues

- When many aliens are on screen at once (the 32-alien swarm especially) the game slows
  down, and a crowded row of aliens is drawn a few lines lower than it is.
- Collisions test whole character cells, not the original's pixel boxes.
