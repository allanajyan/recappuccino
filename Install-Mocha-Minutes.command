#!/bin/bash
set -euo pipefail
trap 'echo; echo "Setup stopped. Keep the error above so it can be diagnosed."; read -r -p "Press Return to close. " || true' ERR
cd "$(dirname "$0")"
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

if ! xcrun --find swiftc >/dev/null 2>&1; then
    echo "Install the Apple Command Line Tools, then double-click this installer again."
    xcode-select --install || true
    read -r -p "Press Return to close. "
    exit 1
fi
if ! command -v brew >/dev/null; then
    echo "Install Homebrew from https://brew.sh and then double-click this installer again."
    read -r -p "Press Return to close. "
    exit 1
fi

echo "Checking transcription and local AI tools…"
brew install python ffmpeg whisper-cpp ollama
mkdir -p "$HOME/.meeting-notes" "$HOME/Applications"
for model_name in base small; do
    model="$HOME/.meeting-notes/ggml-$model_name.bin"
    if [[ ! -s "$model" ]]; then
        echo "Downloading multilingual Whisper $model_name…"
        curl --fail --location --retry 2 --output "$model.download" \
            "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-$model_name.bin"
        mv "$model.download" "$model"
    fi
done

if ! curl -fsS --max-time 2 http://127.0.0.1:11434/api/tags >/dev/null 2>&1; then
    brew services start ollama
    for attempt in {1..20}; do
        if curl -fsS --max-time 2 http://127.0.0.1:11434/api/tags >/dev/null 2>&1; then break; fi
        sleep 1
    done
fi
ollama pull qwen2.5:3b

stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
MOCHA_APP_PATH="$stage/Mocha Minutes by The Geekly Gal.app" MOCHA_NO_OPEN=1 bash build.sh
destination="$HOME/Applications/Mocha Minutes by The Geekly Gal.app"
ditto "$stage/Mocha Minutes by The Geekly Gal.app" "$destination"
open "$destination"
echo "Mocha Minutes by The Geekly Gal is installed in $HOME/Applications. Look for the coffee cup in your menu bar."
read -r -p "Press Return to close. "
