-- SPDX-FileCopyrightText: 2026 Phosphor Works Team
-- SPDX-License-Identifier: GPL-3.0-or-later

-- Bad Apple: plays the braille player in a pane, with a shader pack of this
-- package pushed on that pane, and releases the pack at the end.
--
--   aglow run bad-apple play [split|here|tab] [2d|mesh|flip] [player options]
--
-- The options of Scripts.config.bad-apple give the defaults (README.md). The
-- arguments replace them. Player options go after the options from the
-- configuration, so an argument wins.
--
-- 2d is the braille picture with the phosphor decay (bad-apple.flat).
-- mesh shows the picture as a field of boxes in 3D (bad-apple.mesh).
-- flip changes between the field and the flat picture at each scene cut.
-- flip with --flip-at S plays the flat picture until the first scene cut at or
-- after second S, then the field to the end.
--
-- The packs act only while the player draws: it sets signal 3 to 1 with its
-- first frame and to 0 at the end. The script sets it to 0 before it pushes
-- the pack, so a value from an earlier run does not count.
local script = {}

local WHERE = { split = true, here = true, tab = true }
local MODE = { ["2d"] = true, mesh = true, flip = true }

local config: { [string]: any } = {}
local assets: { [string]: string } = {}
local home = ""

local function expand(path: string): string
    if path == "~" then
        return home
    end
    if string.sub(path, 1, 2) == "~/" then
        return home .. string.sub(path, 2)
    end
    return path
end

function script.on_load(ev)
    config = ev.config or {}
    assets = (ev.package and ev.package.assets) or {}
    home = (ev.package and ev.package.home) or ""
    return nil
end

function script.on_config_changed(ev)
    config = ev.config or {}
    return nil
end

local function fail(ev, text: string)
    return { afterglow.output_error(ev, "bad-apple: " .. text .. "\n"), afterglow.exit(ev, 1) }
end

-- The pack's parameters: the table of the configuration, then the values of
-- the script, which the configuration cannot change.
local function packValues(own: any, fixed: { [string]: number })
    local values = {}
    if type(own) == "table" then
        for k, v in own do
            local t = type(v)
            if type(k) == "string" and (t == "number" or t == "boolean" or t == "string") then
                values[k] = v
            end
        end
    end
    for k, v in fixed do
        values[k] = v
    end
    return values
end

function script.run_command(command, ev)
    if command ~= "play" then
        return nil
    end
    if not ev.pane then
        return fail(ev, "no pane")
    end
    if not assets.player then
        return fail(ev, "the package has no player asset")
    end

    local where = tostring(config.where or "split")
    local mode = tostring(config.mode or "2d")
    local pargs = {}
    for _, a in ev.args do
        if WHERE[a] then
            where = a
        elseif MODE[a] then
            mode = a
        else
            table.insert(pargs, a)
        end
    end
    if not WHERE[where] then
        return fail(ev, "where must be split, here or tab, not " .. where)
    end
    if not MODE[mode] then
        return fail(ev, "mode must be 2d, mesh or flip, not " .. mode)
    end
    local video = expand(tostring(config.video or ""))
    -- exec, not read_bytes: the package has the process permission only.
    local probe = afterglow.await(afterglow.exec("bad-apple-video", { "test", "-f", video }, { timeout_ms = 5000 }))
    if not probe or probe.exit_code ~= 0 then
        return fail(ev, "no video at " .. video .. ". Set the video option in Scripts.config.bad-apple (README.md)")
    end

    local target = ev.pane
    if where == "split" then
        local size = tonumber(config.split_size) or 0.5
        local made, err = afterglow.await(afterglow.split(ev.pane, "right", nil, { size = size }))
        if not made then
            return fail(ev, "split: " .. err.message)
        end
        target = made.pane
    elseif where == "tab" then
        local made, err = afterglow.await(afterglow.new_tab(ev.pane))
        if not made then
            return fail(ev, "tab: " .. err.message)
        end
        target = made.pane
    end

    -- The player's options from the configuration, then the arguments.
    local cache = expand(tostring(config.cache_dir or ""))
    if cache == "" then
        cache = home .. "/.cache/afterglow-bad-apple"
    end
    local argv = { tostring(config.python or "python3"), assets.player,
        "--video", video,
        "--cache", cache,
        "--frame-size", tostring(config.frame_size or "480x360"),
        "--mpv", tostring(config.mpv or "mpv"),
        "--ffmpeg", tostring(config.ffmpeg or "ffmpeg"),
        "--volume", tostring(math.floor(tonumber(config.volume) or 100)),
        "--signals", tostring(config.signals or "all") }
    local flipAt = tonumber(config.flip_at) or -1
    if flipAt >= 0 then
        table.insert(argv, "--flip-at")
        table.insert(argv, tostring(flipAt))
    end
    for _, a in pargs do
        if a == "--flip-at" or string.sub(a, 1, 10) == "--flip-at=" then
            flipAt = 0
        end
        table.insert(argv, a)
    end

    local pack, values
    if mode == "2d" then
        pack, values = "bad-apple.flat", packValues(config.flat, { active = 1 })
    else
        local flip = mode == "flip" and (flipAt >= 0 and 2 or 1) or 0
        pack, values = "bad-apple.mesh", packValues(config.mesh, { active = 1, flip = flip })
    end

    afterglow.await(afterglow.signal(target, 3, 0))
    local pushed = nil
    local made, err = afterglow.await(afterglow.push_shader(target, pack, values))
    if made then
        pushed = made.instance
    else
        afterglow.await(afterglow.output_error(ev, "bad-apple: the shader pack did not load ("
            .. (err and err.message or "no reason") .. "); playing without it\n"))
    end

    local result, oerr = afterglow.await(afterglow.overlay(target, argv, {
        title = "Bad Apple",
        capture = "none",
        env = { BAD_APPLE_PANE = tostring(target.id) },
    }))

    -- Release the pack, also after a cancel.
    if pushed then
        afterglow.await(afterglow.release_shader(target, pushed))
    end

    local out = {}
    local stats = afterglow.await(afterglow.exec("bad-apple-stats", { "cat", cache .. "/last-run.json" }, { timeout_ms = 5000 }))
    if stats and stats.exit_code == 0 and stats.stdout then
        table.insert(out, afterglow.output(ev, stats.stdout))
    end
    if not result then
        table.insert(out, afterglow.output_error(ev, "bad-apple: " .. (oerr and oerr.message or "overlay failed") .. "\n"))
        table.insert(out, afterglow.exit(ev, 1))
    elseif result.exit_code ~= 0 then
        table.insert(out, afterglow.exit(ev, result.exit_code))
    end
    return out
end

return script
