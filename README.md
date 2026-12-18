# opensa2

An open-source reimplementation of **Star Trek: Armada II** (2001), developed by Mad Doc Software. in
[Zig](https://ziglang.org), running the original game's data on modern systems. This repository was mostly coded by Claude.

> **You need your own copy of Armada II** (retail CD or GOG). opensa2
> reads the game's files from your install and includes none of them.

**Status:** playable, still being completed. The 36 campaign missions and
instant action against computer players run, with the original's
interface, sound, music and cutscenes. Some details still differ from the
original; see [docs/PLAN.md](docs/PLAN.md).

## Playing

Put `opensa2.exe` in your Armada II folder and run it, or run it from
anywhere and choose the game's folder when asked (it is remembered). The
folder can also be given with `--data <folder>` or the `OPENSA2_DATA`
environment variable.

In instant action, the computer players marked **(OpenSA2)** are our own:
the original's AI with fixes where it gets stuck. The others behave like
the original's.

Windows is supported as an operating system. Linux and MacOS are supported experimentally.

Saves are kept in `%APPDATA%\opensa2` (Windows) or
`~/.local/share/opensa2` and carry over to later versions.

## Building

Requires Zig **0.17.1**. On Linux install `libx11-dev libxi-dev
libxcursor-dev libgl-dev libpulse-dev`.

```sh
zig build -Doptimize=ReleaseSafe   # the game and tools, into zig-out/bin
zig build test                     # unit tests (no game data needed)
```

Developer builds, debug commands and the tools:
[docs/DEVELOPING.md](docs/DEVELOPING.md).

## License

GPL-3.0-or-later (see [LICENSE](LICENSE)), for opensa2's own code and
documentation only, not the game's files it reads.

Star Trek is a trademark of CBS Studios / Paramount. Armada II is ©
Activision. This project is not affiliated with or endorsed by them.
