# Contributing

Thanks for helping. NX2Apple Online is [NX2Apple](https://github.com/LNPANDY/NX2Apple) with online play, so where a report or a change goes depends on whose part it is.

## Reporting a problem

- **Online play, rooms, friends, Nextendo sign-in, or anything that only happens in NX2Apple Online**: open an [issue here](https://github.com/Lumysia/nx2apple-online/issues/new/choose).
- **The same problem in plain NX2Apple** (building, the library, a game that does not run): report it to [NX2Apple](https://github.com/LNPANDY/NX2Apple/issues). It is fixed there, and this repository picks the fix up on its own.
- **A game's own bug or profile**: that is the engine, [nxnative](https://github.com/seedds/nxnative).

Attach the log (the game's Manage menu, Show game log) and say what you did, what you expected and what happened.

## Pull requests

Pull requests are welcome. Keep one change per pull request and say why it is needed.

- Read [fork/README.md](fork/README.md) first. A change to a file NX2Apple owns is a rule in `fork/rewrite.py`, never a hand edit, or the next sync puts NX2Apple's text back.
- Texts of the fork's own go in `fork/l10n/`, for every language the app speaks, then `python3 fork/rewrite.py apply`.
- Before you push a change to the texts, the rules, the patch queue or `p2p/`, run `fork/precheck.sh`. It takes seconds on Linux or a Mac and catches what the macOS jobs would fail on much later.
- Install the git hooks once with `git config core.hooksPath .githooks`, and do not skip them.

Agents and other tools: follow [AGENTS.md](AGENTS.md) as well.

## NX2Apple's process

The rest of how work goes in (fixes, features and ideas, CI on stacks, short and plain texts, and the notes for AI agents and other tools) is NX2Apple's and holds here too: see [NX2Apple's CONTRIBUTING.md](https://github.com/LNPANDY/NX2Apple/blob/main/CONTRIBUTING.md).
