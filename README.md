# K.O.—SEND

An offline iPhone player for the Teenage Engineering EP–136 K.O. Sidekick. Deck 1 sends stereo audio to USB outputs 1–2, and Deck 2 sends stereo audio to outputs 3–4. Mix and cue on the Sidekick.

## Run on iPhone

1. Open `K.O.—SEND.xcodeproj` in Xcode and select the **K.O.—SEND** scheme.
2. Select the **K.O.—SEND** target, then choose your development team in **Signing & Capabilities**. The project uses automatic signing. If needed, add your Apple account in **Xcode → Settings → Accounts** and enable Developer Mode on the phone.
3. Select your iPhone as the run destination and press **Run**. Once the app is installed, you can disconnect the Mac.
4. Select **USB** under **Settings → Audio Output** for separate deck outputs. Set the Sidekick’s USB input to **Multi** and connect it to the iPhone with a USB-C data cable. Wait for **Connected**.
5. Tap the gear in the header, choose **Import tracks**, and select a folder under **On My iPhone** in Files. The library includes WAV, AIFF, MP3, AAC, and M4A tracks in that folder and its subfolders. Audio stays in Files, and K.O.—SEND remembers the artwork, tempo, beat grid, and waveform on this device.
6. Tap **Load track** in either deck’s artwork and title row to browse the library, then select a track to load it paused. Use the browser’s top controls to sort and filter. **Played** marks tracks that have started normal playback during this app session. To replace a track, tap its artwork and title row again.

The waveform is the seek control. Playing tracks continue through screen lock. **USB** is the default audio output setting. **iPhone** mixes both decks to the output selected in iOS. On a four-channel Sidekick route, the mix uses outputs 1–2. Changing the output setting, disconnecting the active output or interrupting playback pauses the decks. Press **Play** to resume.

The iOS Lock Screen and Control Center show the most recently started deck that’s still playing. Play, Pause, and scrubbing there control the deck shown. Cue previews stay out of Now Playing.

In Settings, **Single** shows Deck 1 and uses outputs 1–2 in **USB** mode. **3.5 mm** temporarily shows one deck and plays stereo through a USB-C to 3.5 mm adapter connected to the Sidekick’s CH1. USB and 3.5 mm playback require the matching connection. Select **iPhone** or **USB** to return to your saved deck layout.

**Cue** starts at the beginning of each newly loaded track. While paused, seek to a new position and tap **Cue** to set it. Tap **Cue** while playing to jump back and pause. Hold **Cue** at the cue point to preview. After two seconds it starts flashing, then accelerates until playback latches and the flashing stops. Release before the switch to return to cue, or press **Play** while holding **Cue** to keep playing immediately.

## Tempo sync

Tap **Master** on the reference deck. Pressing **Play** on the other deck automatically matches the master’s tempo until you set a manual tempo. With both beat grids available and the master playing, automatic sync queues playback on the next master beat. Tap **Sync** to align a deck that is already playing. Tempo changes affect speed and pitch together, like vinyl. When both playing decks have beat grids, Sync also glides the following deck into beat alignment. When a grid is unavailable, use the waveform to line up the beats by hand. Tap **Sync** again to return the deck to its original tempo.

Under **Settings → Tempo Range**, choose **Standard (±10%)** or **Wide (±50%)** for the tempo fader. The platter shows the current BPM and the percentage change from the original tempo. Hold the BPM readout to reset. The platter center flashes orange twice to confirm. The countdown appears below the track duration. A manual adjustment on a following deck takes it out of sync until you tap **Sync** again. Decks following the master track changes to its fader.

Tap the platter four times in rhythm to set a playback BPM. Playback follows the estimate as you keep tapping, and the platter stays orange until two seconds after the last tap. Tap tempo can go beyond either fader range within the audio engine’s supported range. For a track without a detected tempo, the first tap session sets the baseline BPM and later sessions adjust playback speed.

In Settings, **Auto Cue** places Cue and the playhead at the first audible sound on load. **Single** playback stops at the end of a track. **Continuous** plays the next available track on the same deck in the library’s Manual order, stopping at the end of the list. **Load Lock** prevents replacing a track while its deck is playing or cueing.

**Quantize** is on by default in Settings. When a track has a beat grid, pausing, releasing a waveform scrub, and setting a cue snap to the nearest detected beat. Drag clockwise or counterclockwise around the platter to jog freely. The waveform zooms in while you jog and returns to the overview one second after you release the platter.

Drag across the waveform to seek. For finer control, slide your finger down while holding the waveform, then move left or right. Move back up or lift your finger to restore the overview.

When zoomed in with a detected beat grid, the ruler below the waveform shows shorter beat marks and taller bar starts in 4/4. While paused, line up a bar start with the orange playhead and tap **Cue** with your other finger to set it. **Cue** and **Play/Pause** keep the zoom until you lift your scrubbing finger.

## Hardware check

Play two different stereo tracks at the same time. Verify that Sidekick channel 1’s fader and cue control only Deck 1 and channel 2’s control only Deck 2. Confirm left and right orientation, and pause, seek, or replace one deck while the other plays. Lock the phone, then unplug and reconnect USB. Verify that playback stops on disconnect and each track resumes from its saved position only after pressing **Play**. Repeat with Wi-Fi and cellular data off.

An unsigned compile check is available without a development team:

```sh
xcodebuild -project "K.O.—SEND.xcodeproj" -scheme "K.O.—SEND" \
  -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
```
