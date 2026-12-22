# Citri

Citri is a runtime for a collection of inference engines, each running one model family on one kind of hardware, for long contexts and agentic work on a single machine. Engines are distributed as RubyGems. Installing one brings in this gem, which provides the `citri` command and an OpenAI-compatible server with a chat UI.

| Engine | Hardware | Install |
| --- | --- | --- |
| [Qwen4 on Mac](https://github.com/kazuho/citri-qwen4-mac) | Apple silicon | `gem install citri-qwen4-mac` |
| [Muse Glimmer 1.5 on RX 7900 XTX](https://github.com/kazuho/citri-museglimmer15-rx7900xtx) | Radeon RX 7900 XTX | `gem install citri-museglimmer15-rx7900xtx` |
| [Qwen4 on RX 7900 XTX](https://github.com/kazuho/citri-qwen4-rx7900xtx) | Radeon RX 7900 XTX | `gem install citri-qwen4-rx7900xtx` |

Each engine's repository describes its models, what installing it needs, its options and its benchmarks. After installing an engine, start it with `citri --engine NAME --listen`, for example `citri --engine MuseGlimmer15/RX7900XTX --listen`.

Citri was called Citron until December 2026. The new name is Latin for citrons: it has several engines.

## Using Citri

```sh
citri --engine MuseGlimmer15/RX7900XTX --listen
```

- `--engine NAME` (or `-e NAME`) selects the engine. The name maps to the file `citri/engine/<name in lowercase>.rb` and the class `Citri::Engine::<name with :: for />`.
- `--listen` serves the OpenAI-compatible endpoint at `http://127.0.0.1:8080/v1` and the chat UI at `/`. `--listen 9000` or `--listen HOST:PORT` choose another address. The API accepts requests without authentication.
- Without `--listen`, the prompt on stdin is sent to the engine in process as one user message. The answer goes to stdout and any reasoning to stderr.
- `-m SPEC` is short for `--model SPEC`. Every other option goes to the engine as a keyword argument: `--name VALUE` and `--name=VALUE` give `name: "VALUE"`, and `--enable-name` and `--disable-name` give `true` and `false`.
- `citri --engine NAME --help` adds the engine's options to the launcher's.
- `-I DIR` adds a directory to the load path, such as an engine checkout's `lib`.

`Citri::OpenAI#observe` registers a block that the server calls with each completion's events (its start, prompt progress and output pieces, and its finish with usage and timings), for metrics or a monitor kept outside the core. To add such Rack middleware, start the server from a `config.ru` instead of `citri --listen`:

```ruby
require 'citri/launcher'
require 'citri/server'
engine = Citri::Launcher.load_engine('MuseGlimmer15/RX7900XTX').new
# use SomeMetricsMiddleware, engine
run Citri::Server.app(engine, host: '127.0.0.1')
```

## Writing an Engine

An engine is a Rack application. `include Citri::OpenAI` handles routing, JSON, the request fields every engine treats alike, stop strings, UTF-8 buffering, SSE framing and timings. The engine renders and tokenizes a request in `prepare` and generates in `complete`.

`Citri::HFCache.fetch(repo, path)` returns a Hugging Face Hub file, as llama.cpp fetches one: as of the commit `main` points to, from the Hugging Face cache (`HF_HUB_CACHE`, `HF_HOME`, `~/.cache/huggingface/hub`), downloading and resuming as needed. When the Hub is unreachable, or with `HF_HUB_OFFLINE=1`, it uses the cache. Engines name their presets' files with it.

`Citri::PromptCache` keeps one resident sequence with checkpoints, parks other sessions in RAM or an unlinked spill file, and matches prefixes. The engine subclasses it to bind its graphs, prefill and decode. Its target and any drafter save and restore their state as opaque `[parts, meta]` snapshots.

The [API documentation](https://rubydoc.info/gems/citri) lists the methods each provides and expects; it is generated from the comments in [`lib/citri`](lib/citri).

## Developing the Core

This repository holds the `citri` gem. It needs Ruby 3.2 or later with the `rack`, `rackup` and `webrick` gems, and CMake for the chat UI, which comes from llama.cpp's; llama.cpp is a submodule only to fetch or build the UI, and the gem ships the built UI without llama.cpp itself.

```sh
git submodule update --init
rake chat_ui
rake test
```

To run an engine checkout against this one, pass its `lib` with `-I`: `bin/citri -I ../citri-museglimmer15-rx7900xtx/lib --engine MuseGlimmer15/RX7900XTX --listen`. An engine checkout next to this one also finds the core here when the `citri` gem is not installed.
