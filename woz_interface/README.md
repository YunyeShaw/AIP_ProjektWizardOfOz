# WoZ Control – Restaurant Dialogue (MATLAB)

MATLAB Wizard-of-Oz control interface for the restaurant ordering dialogue
(`restaurant_ordering_branching_dialogue.drawio`). The wizard listens to the
participant, clicks the matching customer intent, and the avatar (UE5 MetaHuman)
answers with a prerecorded waiter line.

There are two interfaces that do the same job and share the same dialogue logic:
**Interface A** (`WoZControl`, a `.m` file) and **Interface B** (`runWizardOfOzGUI`, an
App Designer `.mlapp`).

## Contents

- [Overview and files](#overview-and-files)
- [Choosing an interface](#choosing-an-interface)
- [Interface A: WoZControl (.m)](#interface-a-wozcontrol-m)
  - [A1. Start it](#a1-start-it)
  - [A2. Using the GUI](#a2-using-the-gui)
- [Interface B: App Designer app (.mlapp)](#interface-b-app-designer-app-mlapp)
  - [B1. Start it](#b1-start-it)
  - [B2. Screen layout](#b2-screen-layout)
  - [B3. Using the GUI](#b3-using-the-gui)
  - [B4. Editing the layout in App Designer](#b4-editing-the-layout-in-app-designer)
  - [B5. How it is built](#b5-how-it-is-built)
- [UE5 connection modes (both interfaces)](#ue5-connection-modes-both-interfaces)
  - [The three modes](#the-three-modes)
  - [Starting and stopping the fake UE5](#starting-and-stopping-the-fake-ue5)
  - [Port 7000 on macOS](#port-7000-on-macos)
- [MatStreamer mode (school runtime)](#matstreamer-mode-school-runtime)
- [Options (both interfaces)](#options-both-interfaces)
- [Other commands](#other-commands)
- [Dialogue diagram (source and differences)](#dialogue-diagram-source-and-differences)
- [Audio clips](#audio-clips)
- [UE5 protocol (TCP, one JSON object per line)](#ue5-protocol-tcp-one-json-object-per-line)
- [Log format](#log-format)

## Overview and files

| File | Purpose |
|---|---|
| `WoZControl.m` | Interface A: the GUI written in code (start this for the `.m` version) |
| `runWizardOfOzGUI.m` | Interface B: starts the App Designer version of the GUI |
| `WizardOfOzGUI.mlapp` | Interface B: layout only (from the `yunye` branch, unchanged). Never run it directly, see [B4](#b4-editing-the-layout-in-app-designer) |
| `WozGuiController.m` | Interface B: connects the `.mlapp` to the engine (extra controls, callbacks, log/state display) |
| `WozEngine.m` | Dialogue state machine, clip playback, UE5 link and logging, without any UI. Used by **both** interfaces: change dialogue behaviour here, not in the GUIs |
| `dialogueTree.m` | Dialogue tree: states, customer intents, waiter clip IDs and texts. Edit this to change the dialogue |
| `exportClipList.m` | Exports the recording script (all waiter clips) to `clip_list.csv` |
| `ue5Simulator.m` / `ue5_simulator.py` | Fake UE5 endpoint for testing without Unreal |
| `matStreamerMock.m` / `matstreamer_mock.py` | Fake `mat_streamer` (OSC over UDP 9001 + HTTP 9090) for testing [MatStreamer mode](#matstreamer-mode-school-runtime) |
| `audio/` | Waiter recordings, one file per clip: `audio/<clip_id>.wav` |
| `logs/` | Session logs (CSV), one file per session |

Requirements: MATLAB R2021a or later, no toolboxes. The simulator needs Python 3 (the macOS system Python is fine).

Run all commands in the MATLAB Command Window, from this folder:

```matlab
cd path/to/AIP_ProjektWizardOfOz/woz_interface
```

## Choosing an interface

| | A: `WoZControl` (.m) | B: `runWizardOfOzGUI` (.mlapp) |
|---|---|---|
| Start | `WoZControl` | `runWizardOfOzGUI` |
| Window | one wide window (1250×720): intents, gestures, log table on the right | three panels (640×630): dialogue, experiment, controls |
| Layout is edited in | the code (`WoZControl.m`) | App Designer (`WizardOfOzGUI.mlapp`) |
| Participant ID asked | when the program starts | when you press **Start Experiment** |
| Begin the dialogue | press **Start session** | press **Start Experiment** (creates a new session and log file) |
| Restart the dialogue | press **Start session** again (same log) | press **Reset** (same log) |
| Log display | table, newest first | text area, newest first (last 300 lines) |
| Note field for the log | yes | yes |

Both use the same options, the same keyboard shortcuts, the same dialogue
(`dialogueTree.m`), the same UE5 link and write the same CSV log. Use whichever you
prefer; the data you collect is identical.

## Interface A: WoZControl (.m)

### A1. Start it

```matlab
WoZControl                                    % local test, MATLAB plays the audio
WoZControl('ParticipantID','P03')             % skip the ID prompt
WoZControl('UE5Port',7000)                    % with a (fake or real) UE5, see UE5 connection modes
```

A prompt asks for the participant ID, then the window opens. Press **Start session**:
the waiter asks "Are you ready to order?".

### A2. Using the GUI

| Key | Action |
|---|---|
| `1`–`9` | Waiter response buttons (what the avatar will say) |
| `F` | Fallback: "Sorry, could you choose from our menu?" |
| `R` / `S` | Replay last line / stop |
| `Backspace` | Undo last step |
| `Q W E A D Z X C` | Avatar gestures: nod, shake head, smile, listen, think, point at menu, wave, back to idle |

The same actions are available as buttons. The right side shows a table with every
logged action (time, state, action, detail, latency). Type a remark into the note field
and press Enter to add it to the log.

## Interface B: App Designer app (.mlapp)

### B1. Start it

```matlab
runWizardOfOzGUI                              % local test, MATLAB plays the audio
runWizardOfOzGUI('ParticipantID','P03')       % skip the ID dialog
runWizardOfOzGUI('UE5Port',7000)              % with a (fake or real) UE5, see UE5 connection modes
```

Always start it with `runWizardOfOzGUI`. Running `WizardOfOzGUI` or pressing **Run** in
App Designer only shows the bare layout, without any behaviour (see [B4](#b4-editing-the-layout-in-app-designer)).

The window opens in an idle state: the intent buttons are hidden and the controls are
disabled. Press **Start Experiment**, enter the participant ID, and the waiter asks
"Are you ready to order?".

### B2. Screen layout

| Area | Content |
|---|---|
| **Panel 1 – Dialogue** | *Current dialogue*: clip ID and text of the line the waiter is saying. Below it a short description of the current state. *Waiter response*: the lines the avatar can say in the current state, numbered 1–n (up to 8 buttons; only the ones needed are shown). A long line is shortened, `...` means more clips follow, `[salmon]` is the choice that is recorded. Hover for the full text and the customer intent behind it |
| **Panel 2 – Experiment** | *Experiment controls*: current state, dish and drink, UE5 status (grey: off, red: not connected, orange: no reply, green: connected), **Start Experiment**, **Reset**. *Dialogue log*: every logged action, newest first. Note field below the log |
| **Panel 3 – Controls** | **Fallback**, **Replay**, **Stop**, **Undo**, and the eight avatar gesture buttons |

### B3. Using the GUI

The window can be resized with the mouse: all panels, buttons and logs follow the window size (the
waiter response buttons get smaller in a small window).

**Path so far (Panel 1, below the waiter responses).** Every step of the conversation is listed like a
file explorer, each step nested in the previous one: `1 Are you ready to order?` > `2 Great! What would you
like to order?` > `3 Would you like anything to drink? …` > … The newest step is selected. Click an
earlier step to go back to it: the dialogue returns to that state, the later steps disappear and the waiter
response buttons show the options of that state. Nothing is played, so the participant hears nothing; press
**Replay (R)** to let the avatar say that step's line again. The log records `jump  back to step N`.
(Undo goes back one step, this goes back any number of steps.)

**Panel 4 – Dialogue tree (right column).** The whole dialogue from `dialogueTree.m` as a fold/unfold tree:
state > `(customer intent) waiter line [slot]` > next state > … A state that already appeared further up is
shown as `↪ STATE (see above)` instead of being repeated. The current state is highlighted and unfolded
automatically. It is read-only (clicking does not change the dialogue). In MatStreamer mode this panel has a
second tab, *MatStreamer log*. Make the window wider to read long lines, or scroll sideways.


Click the intent buttons, or use the keyboard (same shortcuts as Interface A, see
[A2](#a2-using-the-gui)): `1`–`9` intents, `F` fallback, `R` replay, `S` stop,
`Backspace` undo, `Q W E A D Z X C` gestures. Keys are ignored while the cursor is in
the note field.

- **Start Experiment** asks for the participant ID (unless `ParticipantID` was given),
  starts a new session with its own log file and starts the dialogue. Pressing it again
  ends the running session and starts a new one.
- **Reset** restarts the dialogue from the beginning inside the same session and log.
- Closing the window ends the session (`session,end` in the log).

### B4. Editing the layout in App Designer

```matlab
appdesigner('WizardOfOzGUI.mlapp')
```

`WizardOfOzGUI.mlapp` contains only the layout, so it can be edited and saved freely in
App Designer. Please follow these rules:

- **Do not add code to the `.mlapp`.** When App Designer saves, it rewrites the code and
  deletes everything it does not manage itself (this already happened once). Put
  behaviour in `WozGuiController.m` or `WozEngine.m` instead.
- **Keep the component names** that the controller uses: `UIFigure`,
  `WizardofOzControllerLabel`, `Panel1Dialogue`, `Panel2Experiment`,
  `CurrentdialogueTextArea`, `CustomerWaiterresponsePanel`, `Response1Button` to
  `Response4Button`, `StartExperimentButton`, `ResetButton`, `CurrentstateGreetingLabel`,
  `OSCNotconnectedLabel`, `DialoguelogTextArea`. Renaming one breaks the connection.
- **Positions are not final.** At startup the controller makes the window 150 px taller,
  moves the panels up, widens some labels and adds the extra controls (Panel 3, four more
  intent buttons, state description, note field). To change those, edit
  `buildLayout` in `WozGuiController.m`.
- **Do not edit the `.mlapp` on two branches at the same time.** It is a binary file, so
  git cannot merge it; the last one to commit overwrites the other. Agree who edits it.

### B5. How it is built

```
WizardOfOzGUI.mlapp   layout (App Designer)
        |
WozGuiController.m    callbacks, extra controls, shows state/log      <- Interface B only
        |
WozEngine.m           state machine, playback, UE5 link, log          <- shared with Interface A
        |
dialogueTree.m        states, intents, clips
```

`WoZControl.m` (Interface A) sits on top of the same `WozEngine.m`. The engine knows
nothing about the GUI; it reports changes through four callbacks (`OnState`, `OnSaying`,
`OnLog`, `OnLink`), and the GUI calls its methods (`choose`, `undo`, `restart`,
`fallback`, `replay`, `stop`, `gesture`, `note`, `handleKey`).

## UE5 connection modes (both interfaces)

### The three modes

| Mode | `.m` interface | `.mlapp` interface | UE5 side |
|---|---|---|---|
| Local (default) | `WoZControl` | `runWizardOfOzGUI` | None. MATLAB plays the audio itself |
| Fake UE5 | `ue5Simulator('start')`, then `WoZControl('UE5Port',7000)` | `ue5Simulator('start')`, then `runWizardOfOzGUI('UE5Port',7000)` | A Python script that answers `started` / `done` / `pong`. For testing; it makes no sound |
| Real UE5 | `WoZControl('UE5Host','192.168.0.20','UE5Port',7000)` | `runWizardOfOzGUI('UE5Host','192.168.0.20','UE5Port',7000)` | The UE5 project, which must already be running as a TCP server on that port. If UE5 runs on the same machine, `UE5Host` can be omitted (default `127.0.0.1`) |

**Local:** MATLAB plays the waiter lines. If `audio/<clip_id>.wav` exists, that file is
played; if not, the line is read aloud with the OS text-to-speech (macOS `say`,
Windows SAPI). You can test the whole dialogue tree before recording anything. No
commands are sent anywhere; gesture buttons are only written to the log.

**Fake UE5:** the simulator behaves like the real UE5 project: it replies `started` /
`done` to every clip and `pong` to pings. With a UE5 port, audio output defaults to
`'ue5'`, so MATLAB stays silent and the audio is "UE5's job". To hear the lines while
using the simulator (for example when screen-recording), add `'AudioOutput','both'`.
Check the log to see that commands and replies are flowing.

**Real UE5:** UE5 plays voice, face and body. MATLAB only sends the commands (see the
protocol below).

### Starting and stopping the fake UE5

```matlab
ue5Simulator('start')           % port 7000; a simulator already running on this port is stopped first
ue5Simulator('start', 7001)     % another port
ue5Simulator('stop')            % stop it (port 7000)
ue5Simulator('stop', 7001)
```

To check or stop it from a terminal:

```bash
pgrep -fl ue5_simulator                    # nothing printed = not running
pkill -f "ue5_simulator.py 7000"           # stop the one on port 7000
```

- Closing the GUI does **not** stop the simulator; stop it yourself.
- The simulator may survive restarting MATLAB; use the `pkill` command then.
- Its output goes to `logs/ue5_simulator.log` (the `logs/` folder is created if missing).

### Port 7000 on macOS

On macOS the system's AirPlay Receiver (process `ControlCenter`) also listens on port
7000. In our tests, connections to `127.0.0.1:7000` still reached the simulator. If the
connection fails on your machine, use another port (`ue5Simulator('start',7001)` and
`'UE5Port',7001`) or switch off AirPlay Receiver in System Settings.

The UE5 status in the GUI shows what actually happened: green = UE5 answered, orange =
connected but no reply yet, red = not connected. Note that the simulator also shows
green, so green alone does not prove that the real UE5 is connected.

## MatStreamer mode (school runtime)

The school's `mat_streamer` (MATLAB) streams pre-recorded face/body animation to the Unreal avatar.
It listens for OSC commands on UDP 9001 and reports its state over HTTP on 9090. It sends **no sound**
and sends **nothing back** over UDP. In this mode the waiter's voice is therefore played by MATLAB
(`audio/*.wav`) and the gestures become `/play` commands.

```matlab
matStreamerMock('start')                                   % fake mat_streamer (skip if the real one runs)
runWizardOfOzGUI('Backend','matstreamer')                  % or WoZControl('Backend','matstreamer')
runWizardOfOzGUI('Backend','matstreamer','Character','Taro','TalkFace','Talk', ...
                 'GestureMapFile','gestures.json')
matStreamerMock('stop')
```

| What the operator does | Command sent to `MSHost:MSPort` |
|---|---|
| Gesture button / key | `/play,<Character>,body,<file_id>,0,0,0` |
| Back to idle | `/stop,<Character>,body` |
| Waiter speaks (only if `TalkFace` is set) | `/play,<Character>,face,<TalkFace>,0,0,1` (looped), `/stop,<Character>,face` when the last clip ends |
| Stop button | `/stop,<Character>` |

- Commands are sent as plain comma-separated text, which `mat_streamer` accepts (see its API detail page).
- Gesture to `file_id` mapping: by default `file_id` = gesture name (e.g. `nod`, `wave`) on channel `body`.
  The real names are the `.mat` files in `data/body` and `data/face` of `mat_streamer`; put them in a JSON file:
  ```json
  {"nod":{"channel":"body","file_id":"M_Nod"}, "idle":{"channel":"body","file_id":""}}
  ```
  An empty `file_id` means "stop that channel". Gestures not in the file keep the default.
- The status line shows `MatStreamer: ready` when `GET /state` reports `oscConnected` and `preloadComplete`.
  The log records `ms_connect`, `ms_state`, `gesture` (with the exact command) and `ms_unknown_asset` when a
  `file_id` is not in `/state`.
- UDP sender: `udpport` (Instrument Control Toolbox) if present, otherwise a Java socket, otherwise `nc` (macOS/Linux).
- Options: `Backend` (`'tcp'` default or `'matstreamer'`), `MSHost`, `MSPort` (9001), `MSHttpPort` (9090),
  `Character`, `TalkFace`, `GestureMapFile`, `Echo` (default `true`: every command is also printed in the Command Window as `[OSC -> host:port]  /play,...`). In this mode `UE5Port` and `AudioOutput` are ignored.
- **MatStreamer log**: in this mode Panel 4 gets a second tab that shows `mat_streamer`'s own log
  (polled from `GET /logs?since=<ms>` once a second, newest line on top), e.g.
  `16:52:33 [PlaybackManager] Started session: Taro/body -> wave (120 frames)`. `WARN`/`ERROR`/`DEBUG` lines get
  their level in front. If `/logs` does not answer, it says so once and retries every few seconds.
  This log is a tab of Panel 4 and exists only in the `.mlapp` interface (`runWizardOfOzGUI`).
- The fake runs only on ports 9001/9090: never start it while the real `mat_streamer` is running.
- Not yet checked against the real `mat_streamer`: character name, asset names, whether a looping face
  asset suits speech, and whether lip movement should instead come from the audio.

## Options (both interfaces)

`WoZControl(...)` and `runWizardOfOzGUI(...)` accept the same name/value options:

```matlab
WoZControl('ParticipantID','P03', ...      % skip the ID prompt
           'UE5Host','127.0.0.1', 'UE5Port',7000, ...
           'AudioOutput','ue5', ...        % 'matlab' | 'ue5' | 'both'
           'DoneTimeout',2.0, ...          % extra seconds to wait for UE5 "done"
           'AudioDir','audio', 'LogDir','logs', ...
           'UseTTS',true)                  % TTS placeholder for missing WAVs
```

`AudioOutput` defaults to `'matlab'` when no UE5 port is given, and to `'ue5'` otherwise.
`'both'` plays the audio in MATLAB and in UE5 (for debugging; with a real UE5 the audio
is doubled).

## Other commands

```matlab
exportClipList          % write recording script -> clip_list.csv
ue5Simulator('stop')    % stop the fake UE5
```

## Dialogue diagram (source and differences)

The dialogue tree in `dialogueTree.m` is based on Yunye's diagram on the `yunye` branch
(`restaurant_ordering_branching_dialogue.drawio-2.drawio`, commit `1d3a037` "Changed drawing", 13.11.2026).
The diagram itself is maintained by Yunye; this folder only contains an exported copy.

`diagram/` holds SVG exports of that diagram with the small changes made for this interface:

| File | Content |
|---|---|
| `diagram/dialogue_1_start_and_intents.svg` | Page 1: start, customer intents |
| `diagram/dialogue_2_drinks_and_confirmation.svg` | Page 2: drinks, confirmation, change/cancel |
| `diagram/dialogue_3_implementation_notes.svg` | Page 3: implementation notes |

Changes compared to Yunye's diagram:
- **Ask for recommendation**: "I recommend our chicken salad" is followed by
  "Would you like to order that, or something else?" (W09), the same as special/discount,
  instead of going straight to the drink question.
- **Tea → ginger tea** in the drink options and the waiter lines.

Note: the Mermaid flowcharts in the top-level `README.md` (main branch) were written before the
13.11 diagram update. They do not include "Please take your time" (irrelevant answer), "Start over",
the irrelevant-answer branches or the recommendation flow above, so they no longer match the
diagram or this interface.

## Audio clips

All 27 waiter lines are in `audio/<clip_id>.wav`, generated with the Kokoro TTS model
(kokoro-onnx v1.0, voice `af_heart`, speed 1.0).

- Format: **24 kHz, mono, WAV**. MATLAB (`audioread`/`audioplayer`) plays this as is.
- **Unreal Engine 5:** UE5 imports 24 kHz WAV and resamples at playback, so it works without changes.
  If the project needs a fixed rate (44.1 or 48 kHz, e.g. to match the MetaHuman/lip-sync pipeline
  or the lab's audio interface), resample the files. Do **not** re-generate with Kokoro: Kokoro
  only outputs 24 kHz, and upsampling cannot add detail, so resampling the existing files gives the
  same result.

```matlab
% resample all clips to 48 kHz (writes to audio_48k/)
inDir = 'audio'; outDir = 'audio_48k'; fsOut = 48000;   % or 44100
if ~exist(outDir,'dir'), mkdir(outDir); end
for f = dir(fullfile(inDir,'*.wav'))'
    [y,fs] = audioread(fullfile(inDir,f.name));
    [P,Q] = rat(fsOut/fs);
    audiowrite(fullfile(outDir,f.name), resample(y,P,Q), fsOut);
end
```

`resample` needs the Signal Processing Toolbox. Without it, use `sox in.wav -r 48000 out.wav`
or `ffmpeg -i in.wav -ar 48000 out.wav`.

To change the voice, re-run generation with another Kokoro voice (e.g. `am_michael`) and keep
all 27 clips in the same voice.

## UE5 protocol (TCP, one JSON object per line)

UE5 is the server and MATLAB connects as the client.

MATLAB → UE5
```json
{"event":"play","clip":"W06_special","seq":12,"duration":3.6,"text":"...","state":"ORDER","dish":"salmon","drink":""}
{"event":"gesture","name":"nod","seq":13}
{"event":"stop","seq":14}
{"event":"ping","seq":15}
```

UE5 → MATLAB
```json
{"event":"started","clip":"W06_special","seq":12}
{"event":"done","clip":"W06_special","seq":12}
{"event":"pong","seq":15}
```

- `play`: UE5 plays the Level Sequence for this clip ID (voice + face + body) and sends `done` when it finishes.
- When one intent triggers several clips, MATLAB sends the next clip only after `done` arrives.
  If `done` does not arrive within the expected duration plus `DoneTimeout`, MATLAB sends the next clip anyway and logs `ue5_timeout`.

## Log format

`logs/<ParticipantID>_<yyyyMMdd_HHmmss>.csv`:
`wallclock, t_sec, state, action, detail, clips, seq, latency_ms`

`latency_ms` is the time from a command being sent until UE5's reply. Use it for the timing evaluation.
