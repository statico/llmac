# llmac — design

A tiny Swift CLI over Apple's on-device Foundation Models, with `llm`-style ergonomics.

## Constraints (verified on macOS 26.5.2 / Xcode 26.6 / Swift 6.3.3)

- A bare `swift build` binary can call FoundationModels. No app bundle, no Info.plist, no
  entitlements, no Developer ID. Ad-hoc signing suffices. Homebrew distribution works.
- `swift-tools-version: 6.2` is required; `.macOS(.v26)` is unavailable below it.
- Context window is a hard **4096 tokens**, input + output combined.
- Streaming yields **cumulative snapshots**, not deltas. Must diff before printing.
- Images cannot reach the model until macOS 27. Attachment flags are deferred until then;
  OCR is exposed as its own subcommand instead.
- No embedding API is usable from a CLI. Out of scope.
- No rate limit applies to foreground CLI processes.

## Commands

```
llmac "prompt"              one-shot; reads stdin if piped
llmac -s SYSTEM "prompt"    system prompt
llmac -m NAME "prompt"      model/config selection
llmac -x "prompt"           extract code from fenced blocks
llmac -c "prompt"           continue most recent conversation
llmac --cid ID "prompt"     resume a specific conversation
llmac models                list the 4 model configurations
llmac chat                  REPL
llmac logs                  list stored conversations
llmac ocr [FILE]            OCR an image to stdout; clipboard when FILE is omitted
llmac serve --port 8080     OpenAI-compatible server
llmac shell-init zsh|fish   print shell helpers
```

Prompt text also comes from the clipboard via `-p/--paste`, and from stdin when piped.

## OCR

Model attachments are a macOS 27 feature, so rather than fake a multimodal `-a`, OCR is its own
subcommand that writes plain text to stdout and composes through a pipe:

```
llmac ocr                         # OCR whatever image is on the clipboard
llmac ocr screenshot.png          # OCR a file
llmac ocr - < screenshot.png      # OCR stdin
llmac ocr | llmac "summarize"     # the attach use case, composed
```

Uses Vision's modern `RecognizeTextRequest` (macOS 15+), not the deprecated `VNRecognizeTextRequest`.
`--fast` selects `.fast` over the default `.accurate` recognition level; `--languages` sets
recognition languages. Clipboard reads go through `NSPasteboard` and accept PNG/TIFF image data as
well as file URLs pointing at images. Exits non-zero with a clear message when the clipboard holds
no image.

## Models

No enumeration API exists; the catalog is hardcoded. `UseCase` × `Guardrails` gives four
genuinely distinct configurations:

| name | useCase | guardrails |
|---|---|---|
| `default` | `.general` | `.default` |
| `default-permissive` | `.general` | `.permissiveContentTransformations` |
| `content-tagging` | `.contentTagging` | `.default` |
| `content-tagging-permissive` | `.contentTagging` | `.permissiveContentTransformations` |

Adapters are excluded: the training toolkit's final release is incompatible with OS 27+.

## Storage

`~/.llmac/conversations/<id>.json`, plus a `last` file naming the most recent id.

`Transcript` is `Codable` and `LanguageModelSession(model:tools:transcript:)` rehydrates it —
resume is a first-class API. The on-disk record wraps the transcript with a schema `version`,
`id`, `created`, `model`, and a `title` (first ~60 chars of the opening prompt) for `logs`.

Because a rehydrated transcript counts fully against the 4096-token budget, resume drops the
oldest turns until the transcript fits, always preserving any system prompt.

## Module boundaries

| file | responsibility |
|---|---|
| `Core/ModelCatalog.swift` | name → `SystemLanguageModel`; the 4 entries |
| `Core/SessionStore.swift` | conversation records on disk; load/save/list/trim |
| `Core/Streamer.swift` | snapshot→delta diffing, terminal rendering |
| `Core/Extract.swift` | fenced-code extraction (`-x`) |
| `Core/OCR.swift` | Vision text recognition over image data |
| `Core/Clipboard.swift` | `NSPasteboard` image and text reads |
| `Core/Runner.swift` | builds a session, runs a turn, persists |
| `Commands/*.swift` | ArgumentParser surface, one file per command |
| `Server/*.swift` | NWListener HTTP + OpenAI chat-completions mapping |

## Server mode

`NWListener` with minimal HTTP/1.1 parsing — keeps dependencies to `swift-argument-parser` alone.
Implements `GET /v1/models` and `POST /v1/chat/completions`, streaming and non-streaming (SSE).
Cumulative snapshots are converted to deltas for OpenAI-shaped chunks.

## Extraction (`-x`)

Prefer the first ```` ``` ````-fenced block, stripping an optional language tag. If no fence is
present, return the trimmed response unchanged. This subsumes the manual fence-stripping in the
`cmd` shell function.

## Shell helpers

`llmac shell-init zsh|fish` prints functions mirroring the user's dotfiles:

- `ask` — system prompt carrying `uname -a` and locale, "be brief and concise", piped through
  `glow`/`md2term` when present.
- `cmd` — raw-shell-command system prompt, `-x` for fence stripping, then `print -z` (zsh) or
  `commandline -r` (fish) to load the buffer rather than execute it.

## Errors

Map `SystemLanguageModel.availability` to actionable messages: `.appleIntelligenceNotEnabled`,
`.deviceNotEligible`, `.modelNotReady`. Handle `.exceededContextWindowSize` (suggest a fresh
conversation) and `.guardrailViolation` (suggest a `-permissive` model). Exit non-zero.

## Out of scope

Embeddings; tool calling / MCP; structured output schemas; model image attachments and
`PrivateCloudComputeLanguageModel` (the latter needs a managed entitlement a Homebrew CLI cannot
obtain).
