# Security Audit Report: combine_pdf

## Summary
- **Total:** 6 findings
- **Critical:** 0 | **High:** 2 | **Medium:** 2 | **Low:** 2
- **Status:** Resolved in the current worktree.
- **Scope:** Static review of the Ruby PDF parser/renderer/decrypt paths, public load/parse API, and dependency metadata.
- **Verification:** Ruby was run through `mise exec --` with Ruby 3.4.1. `bundle audit check --update` completed and reported no known vulnerable dependencies. `bundle exec rake test` completed successfully with 12 runs and 33 assertions.
- **Regression coverage:** `test/combine_pdf/security_limits_test.rb` covers decompression limits, parser nesting, PDF name limits, input-size guards, catalog cycle detection, active-content sanitization, and quiet decryption failures.
- **Local probes:** The original probes showed a 1 KiB-scale deflated stream expanding to 1,048,576 bytes without a cap and a 1,500-level nested array parsing without a depth guard. The current implementation adds bounded defaults and explicit options for those paths.

## Resolution Summary
- Added bounded incremental FlateDecode inflation with `max_decompressed_bytes` and `max_compression_ratio`.
- Added parser budgets for structure depth, catalog depth, object count, page count, stream bytes, PDF name length, and unique PDF name count.
- Added `max_input_bytes` to `CombinePDF.load` and `CombinePDF.parse`, with file-size rejection before `IO.read` when possible.
- Added `sanitize: true` / `sanitize_active_content: true` parsing mode to strip active PDF actions, active name trees, AcroForms, and XFA data.
- Bounded document-controlled PDF name interning through a per-parser cache.
- Removed unconditional decryption exception, backtrace, and encryption dictionary output.

## High Findings

### Unbounded FlateDecode Inflation Enables Decompression Bombs
- **Location:** `lib/combine_pdf/filter.rb:68`, `lib/combine_pdf/filter.rb:70`, `lib/combine_pdf/filter.rb:76`; also reached from `lib/combine_pdf/parser.rb:114`-`119` and `lib/combine_pdf/page_methods.rb:872`-`876`
- **Issue:** `PDFFilter.inflate_object` inflates a complete `FlateDecode` stream into memory with `Zlib::Inflate#inflate` and no maximum decompressed size, ratio, timeout, or output cap. Malicious PDFs can provide tiny compressed streams that expand to very large content during object stream parsing or page-copy resource renaming.
- **Root Cause:** The filter layer trusts PDF stream data and stores the full inflated result in `object[:raw_stream_content]`.
- **Fix:** Add parser/filter options such as `max_decompressed_bytes`, `max_compression_ratio`, and `max_stream_bytes`; inflate incrementally; abort with `CombinePDF::ParsingError` once a cap is exceeded; propagate limits through `PDFParser`, object-stream extraction, font CMap parsing, and `Page_Methods#secure_for_copy`.

### Unbounded Recursive Parsing and Page-Tree Traversal Can Exhaust Stack/CPU
- **Location:** `lib/combine_pdf/parser.rb:227`-`228`, `lib/combine_pdf/parser.rb:344`-`353`, `lib/combine_pdf/parser.rb:529`-`534`, `lib/combine_pdf/parser.rb:610`-`611`
- **Issue:** `_parse_` recursively parses nested arrays and dictionaries without a depth limit, and `catalog_pages` recursively follows page tree references without a visited set or traversal budget. A deeply nested PDF structure or cyclic page tree can trigger `SystemStackError`, excessive CPU use, or process termination.
- **Root Cause:** The parser assumes structural nesting and catalog graphs are well-formed and finite.
- **Fix:** Add configurable `max_parse_depth`, `max_catalog_depth`, and `max_objects`/`max_pages` limits; track visited catalog/page objects by identity while traversing; raise `CombinePDF::ParsingError` when limits are exceeded.

## Medium Findings

### Active PDF Content Is Preserved Without a Sanitization Mode
- **Location:** `lib/combine_pdf/pdf_public.rb:321`-`324`, `lib/combine_pdf/pdf_protected.rb:122`-`130`, `lib/combine_pdf/pdf_protected.rb:187`, `lib/combine_pdf/pdf_protected.rb:224`-`227`
- **Issue:** When combining whole PDFs, the code preserves names, outlines, AcroForms, and name trees including `:JavaScript`, `:EmbeddedFiles`, `:Renditions`, and related interactive content. Applications that use CombinePDF to process untrusted uploads and serve the merged output may unknowingly pass through JavaScript actions, embedded files, or launch/rendition content to downstream PDF viewers.
- **Root Cause:** The library is a merger, not a sanitizer, but the API does not expose an opt-in safe/sanitized mode or warn when active content is retained.
- **Fix:** Add an explicit sanitization option that strips or rejects active-content keys and dangerous actions (`/JavaScript`, `/JS`, `/OpenAction`, `/AA`, `/Launch`, `/EmbeddedFiles`, `/RichMedia`, `/Renditions`, and similar). Document that the default merge mode preserves active PDF features.

### Public File Loading Reads Entire Inputs Into Memory
- **Location:** `lib/combine_pdf/api.rb:9`-`12`
- **Issue:** `CombinePDF.load` reads the complete file into memory before parsing. In services that accept user-controlled PDFs, large files can cause memory exhaustion before parser-level checks run.
- **Root Cause:** The public API has no file size guard, streaming path, or parser budget enforcement before `IO.read`.
- **Fix:** Add `max_input_bytes` to `load` and `parse`, check `File.size` before `IO.read` when possible, and reject oversized strings before constructing `PDFParser`.

## Low Findings

### PDF Names Are Interned as Ruby Symbols From Untrusted Input
- **Location:** `lib/combine_pdf/parser.rb:236`-`237`
- **Issue:** Every PDF name token is converted with `to_sym`. On Ruby 3.4.1, a local 5,000-name probe showed the symbols were garbage collected after parsing, so this is not a persistent symbol-table leak on the verified runtime. It still creates document-controlled transient allocations and may be riskier on older runtimes if the gem supports them.
- **Root Cause:** Parsed document-controlled names are represented as process-level symbols instead of bounded document-local values.
- **Fix:** Keep PDF names as strings or a small wrapper type internally, or use a bounded intern cache with name length/count limits. Only convert known internal names to symbols after validation.

### Decryption Failures Print Internal Data and Backtraces
- **Location:** `lib/combine_pdf/decrypt.rb:69`-`73`, `lib/combine_pdf/decrypt.rb:185`-`188`
- **Issue:** Decryption errors print exception objects, messages, full backtraces, and the encryption dictionary to stdout/stderr. In server contexts, malformed encrypted PDFs can leak document metadata or internal paths into logs.
- **Root Cause:** Debug logging is unconditional in exception handling.
- **Fix:** Remove unconditional `puts`/`warn` output from decryption failures or gate it behind an explicit debug option that redacts document-controlled values.
