# Citri

Citri is a Ruby inference engine for long contexts and agentic work on a single GPU. This repository is its core, the `citri` gem: the `citri` command, an OpenAI-compatible server with the llama.cpp chat UI, and the parts every engine shares. Each engine runs one model family on one target and lives in its own repository.

Citri was called Citron until December 2026. The new name is Latin for citrons: it has several engines.

| Engine (`-e`) | Repository | Model |
| --- | --- | --- |
| `Qwen4/Mac` | [`citri-qwen4-mac`](https://github.com/kazuho/citri-qwen4-mac) | Qwen4-35B-A3B on Apple silicon |
| `Qwen4/RX7900XTX` | `citri-qwen4-rx7900xtx` | Qwen4-35B-A3B on an RX 7900 XTX or another RDNA3 Radeon |
| `MuseGlimmer15/RX7900XTX` | `citri-museglimmer15-rx7900xtx` | Muse Glimmer 1.5 30B on an RX 7900 XTX |

Each engine's README has its build steps, models, options and benchmarks.

## Build

Install Ruby 3.2 or later with the `rack`, `rackup` and `webrick` gems, and CMake for the chat UI. The server bundles llama.cpp's chat UI; llama.cpp is a submodule only to fetch or build it, and the gem ships the built UI without llama.cpp itself. Fetch the submodule and prepare the UI:

```sh
git submodule update --init
rake chat_ui
```

`rake test` runs the tests.

Until the gems are installed, check out an engine next to this repository and build it there. The engine finds this checkout in `../citri`, and `-I` points the launcher at the engine.

## Using Citri

```sh
bin/citri -I ../citri-qwen4-rx7900xtx/lib -e Qwen4/RX7900XTX --listen --model /path/to/model.gguf
```

- `-e NAME` selects the engine. The name maps to the file `citri/engine/<name in lowercase>.rb` and the class `Citri::Engine::<name with :: for />`.
- `--listen` serves the OpenAI-compatible endpoint at `http://127.0.0.1:8080/v1` and the chat UI at `/`. `--listen 9000` or `--listen HOST:PORT` choose another address. The API accepts requests without authentication.
- Without `--listen`, the prompt on stdin is sent to the engine in process as one user message. The answer goes to stdout and any reasoning to stderr.
- `-m SPEC` is short for `--model SPEC`. Every other option goes to the engine as a keyword argument: `--name VALUE` and `--name=VALUE` give `name: "VALUE"`, and `--enable-name` and `--disable-name` give `true` and `false`.
- `citri -e NAME --help` adds the engine's options to the launcher's.

## Writing an engine

An engine is a Rack application. `include Citri::OpenAI` handles routing, JSON, the request fields every engine treats alike, stop strings, UTF-8 buffering, SSE framing and timings. The engine renders and tokenizes a request in `prepare` and generates in `complete`. [`lib/citri/open_ai.rb`](lib/citri/open_ai.rb) lists the methods it provides.

`Citri::HFCache.fetch(repo, path)` returns a Hugging Face Hub file, as llama.cpp fetches one: as of the commit `main` points to, from the Hugging Face cache (`HF_HUB_CACHE`, `HF_HOME`, `~/.cache/huggingface/hub`), downloading and resuming as needed. When the Hub is unreachable, or with `HF_HUB_OFFLINE=1`, it uses the cache. Engines name their presets' files with it.

`Citri::PromptCache` keeps one resident sequence with checkpoints, parks other sessions in RAM or an unlinked spill file, and matches prefixes. The engine subclasses it to bind its graphs, prefill and decode. Its target and any drafter save and restore their state as opaque `[parts, meta]` snapshots. [`lib/citri/prompt_cache.rb`](lib/citri/prompt_cache.rb) describes the protocol.
