# Room EQ for Lyrion

A Lyrion Music Server plugin that measures how a player's speakers sound at your listening position and
corrects the room's worst problems (mostly bass peaks) per channel, through the
[SqueezeDSP](https://github.com/FoxenfurterUK/SqueezeDSP) plugin. Everything is done from one web page:
no REW, no exporting and importing of filter files.

**Discussion and support:** [Lyrion forum thread](https://forums.lyrion.org/forum/user-forums/3rd-party-software/1847485-announce-room-eq-measure-your-room-and-correct-it-through-squeezedsp) · Bug reports: [GitHub issues](https://github.com/nas963/lyrion-roomeq-plugin/issues)

![Measured response of both channels](docs/response.png)
<sub>Three seats on a sofa, left and right channel: thin lines are the measurements, thick the expected result of the correction, dotted the measurement made with the correction on. Dashed vertical lines mark the room modes.</sub>

- [What you need](#what-you-need)
- [Install](#install)
- [Measuring](#measuring)
- [Correction](#correction)
- [How it works with SqueezeDSP](#how-it-works-with-squeezedsp)
- [Tips](#tips)
- [Troubleshooting](#troubleshooting)

## What you need

- **Lyrion Music Server 9 on Linux** with `arecord` (alsa-utils) for a microphone on the server.
- **A microphone**, one of:
  - a USB measurement microphone plugged into the server (miniDSP UMIK-1 or similar), best with its
    calibration file;
  - a phone or laptop, through the page's HTTPS address: its own microphone (good for a first look; phone
    microphones are not calibrated and are often weak in the deep bass) or a USB measurement microphone
    plugged into it.
- **SqueezeDSP** (from the Lyrion plugin list) to apply the correction. Measuring works without it.

Tested with a miniDSP UMIK-1 plugged into the server (Linux, Lyrion 9.1), and on an iPhone 16 both with its
own microphone and with the UMIK-1 plugged into its USB port; on the iPhone 16 the two gave similar results.
Other phones and microphones have not been tried, and there the differences can be large.

A measurement microphone plugged into a phone makes it easy to measure rooms where the server is far away:
open the page's HTTPS address on the phone, choose "Microphone on this device", load the calibration file
and measure, with no cable to the server.

## Install

In Lyrion: *Settings - Manage Plugins*, add this repository at the bottom of the page:

    https://nas963.github.io/lyrion-roomeq-plugin/repo.xml

then tick **Room EQ** and restart Lyrion. Open it from the plugin settings (*Room EQ* - *Open the Room EQ
page*), or directly at `http://<server>:9000/plugins/RoomEQ/index.html`.

## Measuring

1. **Room**: give it a name and its size (length x width x height in meters). The size is used to mark the
   room modes on the graph. Each room is tied to one player.
2. **Microphone**: choose the server microphone, or "Microphone on this device" (open the secure address
   the page shows; the browser asks once to accept its self-signed certificate). Load the calibration file
   of a measurement microphone (UMIK-1: the 0 degree file when it points at the speakers, 90 degree when it
   points up).
3. Put the microphone at ear height at the listening position, set the volume to a normal listening level
   and press **Measure**. A sweep plays on the left speaker, then on the right. Peaks around -30 to -10 dBFS
   are fine; the page warns about clipping or a too quiet recording.
4. Measure a few positions around the seat (for example left, center and right of a sofa). The correction
   uses the average, so it fixes what is common to all seats and leaves narrow spot effects alone.

The list keeps every measurement with its label, level and microphone. Untick one to leave it out.

## Correction

- **Target**: Harman in-room, BBC dip, B&K tilt or flat.
- **Correct up to**: the upper limit of the correction (500 Hz is a good start: above that a room is
  mostly fine and speakers should not be "corrected").
- **Boost**: cuts only (recommended), or up to +3 / +6 dB. Dips in a room are often cancellations that a
  boost cannot fill.
- **Filters per channel**: the most parametric filters the fit may use.

Each channel gets its own fit, shown as a graph: measured (thin), the filters, and the corrected response
(thick). You can **edit the filters by hand on the graph**: drag a point (frequency and gain), use the mouse
wheel for Q, double-click to add or remove a filter, or type the values in the table. *Copy (REW)* gives
the filters as text.

![Correction per channel, editable on the graph](docs/correction.png)
<sub>The correction card: target and limits, the fit of each channel with its filters (drag the numbered points), and Apply to the player.</sub>

**Presets** keep named settings per room, for example "Harman", "Flat" and "Night". Choosing one applies it
to the player at once when its correction is on. All settings and the analysis results are kept on the
server, so every browser and phone shows the same.

**Apply to <player>** sends the correction to SqueezeDSP as a stereo FIR filter, with a preamp that keeps
the output from clipping. **Turn correction off** returns the player to native playback.

Measurements made while a correction was on are marked **EQ** in the list and drawn dotted: they show the
result, and are never used for a new fit.

## How it works with SqueezeDSP

On its own, SqueezeDSP takes over every player and every format. Room EQ limits it:

- only players **with a Room EQ correction** play through SqueezeDSP; all other players stay native;
- **DSD** (dsf, dff) stays with Lyrion or the DSDPlayer plugin on every player;
- the **AudioIn** plugin's live input is corrected too on a corrected player (recordings are not).

The DSP switch in SqueezeDSP's own settings of a player still works: when it is off, the page shows the
correction as paused.

## Tips

- A correction is only as good as the measurements: keep the microphone still, close doors and windows,
  and measure at a level well above the room noise.
- Start with cuts only and up to 300-500 Hz. Listen for a few days before changing more.
- After applying, measure again: the dotted EQ curves show what the correction really did.

## Troubleshooting

- **No microphone on the server**: check that `arecord -l` lists it and that Lyrion's user may use the
  sound card (group `audio`).
- **"Microphone on this device" is not offered**: the page has to be opened through its HTTPS address.
- **A player plays nothing after applying**: check the Lyrion log for SqueezeDSP messages, and turn the
  correction off from the page.

## License

GPL-2.0, see [LICENSE](LICENSE).
