# Changelog

## v0.3.1

- Scope `nstandard` to the `:dev` and `:test` environments so it is no longer pulled in as a dependency of the released package.
- Require confuse 0.4.1, which no longer pulls in `nstandard` either.
- Update dependencies.

## v0.3.0

- Only use an xdelta3 patch for a file when it is smaller than the file itself, and skip files under 22 bytes, where a patch cannot win.
- Build the delta from a copy of the target firmware, replacing only the patched files, instead of re-zipping everything. Files that are not patched keep their original compression.
- Return `{:error, :no_changes_in_delta}` when no file got a useful patch, and `{:error, :delta_larger_than_target}` when the delta is not smaller than the target firmware. No delta file is left behind in either case.
- `mix fwup.delta` reports these errors instead of crashing.
- Require confuse 0.4, which reads `block-cache-size-mb` from fwup configs.
- When the target firmware sets `block-cache-size-mb`, pass it to xdelta3 as the source window (`-B`), as NervesHub does.

## v0.2.0

- Remove files from deltas if they are not used in upgrade tasks.

## v0.1.0

- Library for generating [fwup](https://github.com/fwup-home/fwup) delta updates from Elixir. Fwup itself does not provide a way to generate delta updates.
- Mix task for generating delta updates.
