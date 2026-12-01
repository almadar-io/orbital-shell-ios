# Changelog

## Unreleased

- Carries the orb 19.5 kernel, with shared values read once per repaint and a boot that parses the program once.
- Native GPU path: launch fixes, and canvas scenes built per drawable.
- Entity models: `id` is optional on the generated Swift models, since a create carries none until the store mints it.
- Mobile parity: the native icon map covers the shipped corpus, and the audio port carries playback.
- Declares the IR it accepts (`orbProgram.ir`, IR 2, the IR orb 19.5 emits), so an `orb update` that checks it installs the shell only for a matching orb.
