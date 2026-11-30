# openfastz
OpenFAST for FIX/FAST market depth, in Zig: a FAST 1.1 codec plus price-ladder order books.

## Features
- `src/fast.zig`: FAST codec — stop-bit integers/ASCII strings, presence maps, operators
  (none, constant, default, copy, increment, delta), optional (nullable) fields, sequences,
  template-driven `Encoder`/`Decoder` with previous-value dictionaries.
- `src/depth.zig`: `MDIncrementalRefresh` / `MDSnapshotFullRefresh` templates and `Market`/`Book`
  handling MDUpdateAction (new/change/delete), MDEntryType (bid/offer) and MDPriceLevel.

Limitations: integers are 64-bit, prices are scaled integers (no decimal type), delta is integer-only,
no byte vectors, groups or template references.

## Usage
Requires Zig 0.16 or newer.

    zig build test
    zig build run -- demo
    zig build run -- decode feed.bin   # raw FAST stream, no framing
