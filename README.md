# snake-asm

A small Snake game for **x86-64 Linux**, written in **NASM assembly**. It runs in
a terminal, uses no libc and no external libraries: everything goes through raw
Linux syscalls (`read`, `write`, `ioctl`, `nanosleep`, `exit`).

## Requirements

- Linux on x86-64 (any normal desktop/server distribution)
- `nasm` (assembler)
- `ld` (from binutils, used as the linker)
- A terminal that understands basic ANSI escape codes (any modern terminal)

Install the tools on Debian/Ubuntu:

```sh
sudo apt-get install nasm binutils
```

On Fedora/RHEL:

```sh
sudo dnf install nasm binutils
```

## Build

```sh
nasm -f elf64 snake.asm -o snake.o
ld -o snake snake.o
```

Or with the included Makefile:

```sh
make
```

## Run

```sh
./snake
```

The terminal is switched to raw-ish mode (no echo, no line buffering) while the
game runs, and it is restored when you quit or lose. The cursor is hidden during
play and shown again on exit.

## Controls

| Key | Action |
| --- | --- |
| `W` / `↑` | move up |
| `S` / `↓` | move down |
| `A` / `←` | move left |
| `D` / `→` | move right |
| `Q` | quit |

Reversing straight back into yourself is ignored, so you cannot kill the snake
by pressing the opposite direction.

## How it works

- **Playfield** is a 32 x 20 grid drawn with a `#` border. The board lives in a
  byte array where `0` = empty, `1` = snake, `2` = food.
- **Snake body** is a ring buffer of 1024 cell indexes with a head and a tail
  pointer. A normal move writes the new head and clears the old tail cell;
  eating food skips clearing the tail, which is how the snake grows.
- **Rendering** builds one whole frame in a buffer (`ESC[H` plus 20 rows plus a
  status line) and writes it with a single `write` syscall. `ESC[?25l` hides the
  cursor on start, `ESC[?25h` shows it again on exit.
- **Input** is read with `read(0, buf, 1)` in non-blocking mode (`VMIN=0`,
  `VTIME=0`), so the game never waits on the keyboard. Arrow keys arrive as the
  3-byte sequence `ESC [ A/B/C/D` and are handled by reading two more bytes.
- **Timing** uses `nanosleep` with a 130 ms tick, which sets the game speed.
- **Food placement** uses a 64-bit linear congruential generator seeded from
  `rdtsc`, retrying until it hits an empty cell.
- **Score** goes up by 10 per food cell. Filling the whole board wins.

## Files

| File | Purpose |
| --- | --- |
| `snake.asm` | the whole game, single NASM source file |
| `Makefile` | `make` / `make clean` |
| `README.md` | this file |

## Notes

- The game assumes a terminal at least 34 columns wide and 24 lines tall.
- Because `stdin` must be a terminal, running it with redirected input (for
  example `./snake < /dev/null`) prints `snake: stdin is not a terminal` and
  exits with status 1.
- Quitting with `q` exits with status 0.
