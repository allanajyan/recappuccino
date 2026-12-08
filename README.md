# Mocha Minutes by The Geekly Gal v0.1.5 for Mac

Created by [The Geekly Gal](https://projects.thegeeklygal.com/).

## Install

Requires macOS 15 or later, Apple Command Line Tools with a macOS 15 or newer SDK, and Homebrew. On a Mac with those prerequisites, unzip the download, quit any open copy of Mocha Minutes after saving your meeting, then double-click **Install-Mocha-Minutes.command**. The installer downloads the tools and local models, starts Ollama if needed, builds **Mocha Minutes by The Geekly Gal.app** into your user Applications folder, and opens the app. The first setup can take a while. Open the newly named app from your user Applications folder after installation if you also have an earlier copy.

If macOS prevents the command from opening or it opens in an editor, open Terminal, type `bash` followed by a space, drag **Install-Mocha-Minutes.command** from Finder into Terminal, then press Return. If the installer reports a missing prerequisite, install it and run the installer again. Get Homebrew from https://brew.sh/.

## How to use

1. Open Zoom, Teams, or your meeting browser. Click the coffee cup → **Open Mocha Minutes**. Drag or resize the window as needed.
2. Tell participants and get permission before recording. Choose **App or browser**, click **Start Transcribing**, then select Zoom, Teams, Chrome, Safari, or whichever app plays your call. The picker authorizes that entire app, which can include audio from its other windows or tabs. If the meeting meter stays quiet while the call is audible, stop and try **System audio**. Select a display in the picker to capture system audio, including other apps and notifications. Grant microphone access if prompted. Choose your mic in System Settings → Sound → Input.
3. **Live notes** opens as recording starts and shows incoming transcript excerpts as they are transcribed. The preview listens to the selected meeting source. The complete transcript uses both recorded tracks when available and can process one track if the other is missing. Separate live meters show incoming meeting audio and microphone activity. Sound from the meeting source can include voices, music, or notifications. The selected app name is available on macOS 15.2 or later when the picker supplies it.
4. Click **Stop Transcribing** to save the full transcript automatically. With **Enable AI** on, stopping also generates a meeting summary. Click **Open transcript** or **Open notes** to read the results. **Re-transcribe recording** regenerates the saved transcript without requesting an AI summary. It uses the current meeting, or asks you to choose a saved meeting folder when no current recording is available.
5. Click **Open recordings folder** in the main window or coffee cup menu to find saved meetings. In the main window, **How to use** shows the quick instructions.

Once capture starts, recordings are organized under `~/Library/Application Support/Meeting Notes` in folders such as **Meeting 2026-12-08**, with a numbered suffix for additional meetings on the same day. The folder is visible during capture. Incoming preview excerpts are saved in live-transcript.txt as they arrive. The full two-track transcript is written to transcript.txt after stopping, and notes.md is written when AI summarization is enabled. A browser source can include audio from other tabs in that browser.

## Transcription languages

Recappuccino automatically detects the spoken language with a multilingual Whisper model and supplies Taglish context for mixed English and Tagalog. Recording starts directly from your audio source. The live preview uses Whisper Base, while saved recordings use Whisper Small when installed. Use **Re-transcribe recording** to regenerate a saved transcript.

Report bugs using **Report an issue** in the app or on [GitHub Issues](https://github.com/allanajyan/recappuccino/issues).

## Discord and other system audio

If the app picker or display-based System audio mode misses Discord, choose **Direct audio** and click **Start Transcribing** while the call is playing. This uses a private macOS Core Audio tap independently of the screen-sharing picker. Grant macOS system audio and microphone permission if prompted. Direct audio includes sound from other apps and notifications, so check the meeting meter before relying on the recording.

## AI Helper

Turn on **Enable AI** and move its separate window where you want it. It shows whether it’s listening, checking for a question, or unable to process audio. It displays written suggestions privately. If conversation continues while a reply is being drafted, the helper checks newly transcribed speech once the reply finishes. Expand **What the helper heard** to inspect the latest excerpt. Automatic suggestions use recent transcript excerpts together to recognize questions or requests that span chunks. Use the **Ask** box to request help directly. It works before a meeting too, so you can test the local AI connection without recording. The preview transcribes short audio chunks, so the first text takes several seconds and can take longer on slower Macs. If processing falls behind, the preview prioritizes recent audio. The full recording is still available for automatic transcription when you stop. Whisper and Ollama process locally.

This ZIP contains a local build installer. The installer and audio capture require verification on a Mac.
