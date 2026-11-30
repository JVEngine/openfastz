# openfastz
OpenFAST for FIX/FAST market depth, in Zig: a FAST 1.1 codec plus price-ladder order books.

## Features
- `src/xml_templates.zig`: loads FAST 1.1 XML template definitions (`xml_templates.load(arena, xml)`).
- `src/fast.zig`: FAST codec — stop-bit integers/ASCII strings, presence maps, operators
  (none, constant, default, copy, increment, delta, tail), optional (nullable) fields, sequences,
  template-driven `Encoder`/`Decoder` with previous-value dictionaries.
- `src/depth.zig`: `MDIncrementalRefresh` / `MDSnapshotFullRefresh` templates and `Market`/`Book`
  handling MDUpdateAction (new/change/delete), MDEntryType (bid/offer) and MDPriceLevel.

Also supported: field/template/global/named dictionary scopes (XML default is global, as in the FAST spec), decimal (exponent/mantissa, whole-value operators), byte vector, Unicode string (UTF-8), 32-bit integer range checks, group (optional or
mandatory, own presence map) and static/dynamic template reference fields.

Limitations: integers are 32- or 64-bit, delta is integer/ASCII only (not decimal), tail is ASCII only
(encoder rejects values shorter than the base), type-scoped dictionaries are not supported, decimal exponent/mantissa sub-operators are not supported.

## Usage
Requires Zig 0.16 or newer.

    zig build test
    zig build run -- demo
    zig build run -- decode feed.bin   # raw FAST stream, no framing
    zig build run -- dump templates.xml feed.bin [template-id]   # decode any stream using XML templates;
                                                                 # template-id seeds the copied id when joining mid-stream
                                                                 # never exits on bad data: failed messages are reported,
                                                                 # decoder state is rolled back, and decoding resyncs by
                                                                 # probing forward; unknown prior state decodes as null
