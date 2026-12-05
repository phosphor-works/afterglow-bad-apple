<!--
SPDX-FileCopyrightText: 2026 Phosphor Works Team
SPDX-License-Identifier: GPL-3.0-or-later
-->

# afterglow-bad-apple

An [Afterglow](https://github.com/phosphor-works/Afterglow) package that plays the Bad Apple!! video as braille in a
pane, in step with its audio. A shader pack adds a phosphor decay to the picture, or shows it as a 3D field of boxes.

## Requirements

| Program | Use |
| --- | --- |
| Afterglow with the package library (`afterglow pkg`) and `afterglow.push_shader` | Runs the package and its shader packs |
| Afterglow with the `graph` key of pack metadata (phosphor-works/Afterglow#264) | Runs the passes of the mesh pack |
| `python3` with `numpy` | Runs the player |
| `mpv` | Plays the audio, which is the clock of the player |
| `ffmpeg` | Converts the video to frames on the first run |

The package does not include the video. Get a copy of the Bad Apple!! video yourself.

## Install

Install the package in the package library of Afterglow, then turn it on.

1. Clone the repository into the package library. The directory name must be `bad-apple`, the ID of the package:

   ```sh
   git clone https://github.com/phosphor-works/afterglow-bad-apple \
       ~/.local/share/phosphor-works/afterglow/packages/bad-apple
   ```

2. Put the video at `~/.local/share/afterglow-bad-apple/bad-apple.mp4`, or set the `video` option to its path (see
   "Configuration").
3. Turn the package on:

   ```sh
   afterglow pkg enable bad-apple
   ```

   You can also choose **Bad Apple** in **Packages…** of the command palette.
4. Read the permission that the package asks for, and approve it. The package needs `process` to run the player.

Result: Afterglow writes `Scripts.packages.bad-apple` in `config.json`, and a running Afterglow loads the package at
once. `afterglow pkg list` shows it as `on`. `afterglow ctl scripts` shows the errors of a load.

On the first run the player converts the video to frames in `~/.cache/afterglow-bad-apple`. This takes about a
minute. Later runs use the frames file again. A new video, or a change to the video file or to `frame_size`, makes a
new frames file.

### Update

1. Pull the new version: `git -C ~/.local/share/phosphor-works/afterglow/packages/bad-apple pull`.
2. If the update asks for a new permission, run `afterglow pkg enable bad-apple` again and approve it.

Result: Afterglow loads the new version at once. Until you approve a new permission, the package shows as
`needs-approval` and does not load.

### Remove

1. Turn the package off: `afterglow pkg disable bad-apple`.
2. Delete `~/.local/share/phosphor-works/afterglow/packages/bad-apple`.
3. Delete `~/.cache/afterglow-bad-apple` to remove the frames file.

### Work on the package

A package in a scripts directory is your own: it loads with no approval, and a change loads at once. To change the
package, link your checkout into the scripts directory:

```sh
ln -s "$PWD/afterglow-bad-apple" ~/.config/phosphor-works/afterglow/scripts/bad-apple
```

The copy in the scripts directory overrides the copy in the package library.

## Use

Run the command from a pane, or select **Bad Apple** in the command palette:

```sh
aglow run bad-apple play [split|here|tab] [2d|mesh|flip] [player options]
```

| Argument | Effect |
| --- | --- |
| `split` | Plays in a new pane to the right |
| `here` | Plays in the current pane |
| `tab` | Plays in a new tab |
| `2d` | Shows the braille picture with the phosphor decay (`bad-apple.flat`) |
| `mesh` | Shows the picture as a field of boxes in 3D (`bad-apple.mesh`) |
| `flip` | Changes between the field and the flat picture at each scene cut |

| Player option | Effect |
| --- | --- |
| `--volume N` | Sets the volume, from 0 to 100 |
| `--start S` | Starts at second S |
| `--length S` | Stops after S seconds |
| `--flip-at S` | With `flip`, shows the flat picture until the first scene cut at or after second S, then the field |
| `--signals all\|cuts\|none` | Sets which shader signals the player sends (see "Signals") |

Press Ctrl+C to stop. At the end the command prints the stats of the run: frames shown and dropped, and the lag
behind the audio.

## Configuration

Set the options in `Scripts.config.bad-apple` of the Afterglow `config.json`. `afterglow pkg info bad-apple` lists them.
A change applies to the next run. The
arguments of the command replace the options.

| Option | Default | Effect |
| --- | --- | --- |
| `video` | `~/.local/share/afterglow-bad-apple/bad-apple.mp4` | The video file |
| `where` | `"split"` | `split`, `here` or `tab` |
| `mode` | `"2d"` | `2d`, `mesh` or `flip` |
| `split_size` | `0.5` | The part of the pane that a split takes, from 0 to 1 |
| `volume` | `100` | The volume, from 0 to 100 |
| `signals` | `"all"` | `all`, `cuts` or `none` |
| `flip_at` | `-1` | The second for `--flip-at`. A value below 0 turns it off |
| `frame_size` | `"480x360"` | The size of the frames file in braille dots. The player scales each frame to the pane |
| `cache_dir` | `""` | The directory of the frames file and of `last-run.json`. Empty means `~/.cache/afterglow-bad-apple` |
| `python`, `mpv`, `ffmpeg` | `"python3"`, `"mpv"`, `"ffmpeg"` | The programs that the package runs |
| `flat` | `{}` | Parameter values for `bad-apple.flat`, such as `{"decay": 1.2, "bloom": 0.8}` |
| `mesh` | `{}` | Parameter values for `bad-apple.mesh`, such as `{"grid": 120, "height": 0.4}` |

The `grid` parameter of `bad-apple.mesh` sets the number of box columns, from 16 to 320. The default is 240. The rows
follow at 4:3, so the default field is 240x180 boxes. Fewer columns give larger boxes.

The package always sets the parameters `active` and `flip`. The `flat` and `mesh` options cannot change them. Each
pack's `metadata.json` lists its other parameters with their ranges.

An example:

```json
"Scripts": {
    "config": {
        "bad-apple": {
            "video": "~/Videos/bad-apple.mp4",
            "where": "tab",
            "mode": "mesh",
            "volume": 60,
            "mesh": { "grid": 120, "height": 0.35 }
        }
    }
}
```

## Signals

The player sends shader signals to its pane through the control socket of Afterglow.

| Channel | Value | Sent with |
| --- | --- | --- |
| 0 | The frame number, at each frame | `all` |
| 1 | 1 at each scene cut | `all`, `cuts` |
| 2 | 0 at the start, then 1 at the flip point of `--flip-at` | `all`, `cuts` |
| 3 | 1 from the first frame, 0 at the end | Always |

The packs act only while signal 3 is 1. Until the first frame, the pane shows as it is, with no effect.

## License

The code and the shader packs are `GPL-3.0-or-later`. `package.json` and the pack metadata are `CC0-1.0`. The license
texts are in `LICENSES/`.
