-- SPDX-FileCopyrightText: 2026 Phosphor Works Team
-- SPDX-License-Identifier: GPL-3.0-or-later

-- Bad Apple: plays the braille player in a pane, with an effect of this
-- package on that pane.
--
--   aglow run bad-apple play [split|here|tab] [2d|mesh|flip] [player options]
--
-- The options of Scripts.config.bad-apple give the defaults (README.md). The
-- arguments replace them. Player options go after the options from the
-- configuration, so an argument wins.
--
-- 2d is the braille picture with the phosphor decay and sparks.
-- mesh shows the picture as a field of boxes in 3D that bounce to the music.
-- flip changes between the field and the flat picture at each scene cut.
-- flip with --flip-at S plays the flat picture until the first scene cut at or
-- after second S, then the field to the end.
--
-- The effect is a render graph (graph.luau) when the device can run compute
-- passes and the player sends all signals. The script reads the frames file of
-- the player and writes the frames into a ring in a storage buffer, ahead of
-- the audio. The GPU picks the frame of signal 0 (the frame of the audio
-- clock), so the picture needs no script work in step with the audio.
-- Otherwise the script pushes the shader packs of the package
-- (bad-apple.flat, bad-apple.mesh), which read the braille text only.
--
-- The effect acts only while the player draws: it sets signal 3 to 1 with
-- its first frame and to 0 at the end. The script sets it to 0 before it
-- starts the effect, so a value from an earlier run does not count.
local graph = require("graph")

local script = {}

local WHERE = { split = true, here = true, tab = true }
local MODE = { ["2d"] = true, mesh = true, flip = true }
-- read_bytes reads and inflates at most 1 MiB, and graph_frame writes at
-- most 1 MiB.
local MAX_BYTES = 1048576
-- The frames that the script keeps written ahead of the frame on the GPU.
-- With the ring of 128 slots, the GPU can run 32 frames ahead of the newest
-- readback before the script writes over a frame that it shows.
local AHEAD = 96

local config: { [string]: any } = {}
local assets: { [string]: string } = {}
local home = ""
-- The runs that play through a graph, by graph ID.
local feeds: { [number]: any } = {}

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

-- The graph's uniforms from the parameters of the configuration. The packs
-- name them in camelCase, and the graph in snake_case. decay is the trail of
-- the flat view in bad-apple.flat, and the sink time of the boxes in
-- bad-apple.mesh, whose flat view has decay2d.
local function graphValues(mode: string, own: any): { [string]: number }
    local values = {}
    if type(own) ~= "table" then
        return values
    end
    for k, v in own do
        if type(k) == "string" and type(v) == "number" then
            local key = string.gsub(k, "%u", function(c)
                return "_" .. string.lower(c)
            end)
            if key == "decay" then
                key = if mode == "2d" then "trail" else "sink"
            elseif key == "decay2d" then
                key = "trail"
            end
            if key ~= "mix" and key ~= "flip" then
                values[key] = v
            end
        end
    end
    return values
end

-- The value of a player option in the arguments: "--name V" or "--name=V".
local function optionOf(args: { string }, name: string): string?
    local value = nil
    for i, a in args do
        if a == name then
            value = args[i + 1]
        elseif string.sub(a, 1, #name + 1) == name .. "=" then
            value = string.sub(a, #name + 2)
        end
    end
    return value
end

-- The header of the frames file and the offset of each frame record, from
-- reads of 1 MiB with no inflate. offsets[f + 1] is the offset of frame f, and
-- offsets[frames + 1] the end of the last record. Gives an error text, and
-- the error code of a read that failed.
local function loadIndex(feed): (string?, string?)
    local offsets = {}
    local at = 0
    local header = nil
    while true do
        local data, err = afterglow.await(afterglow.read_bytes("bad-apple-index", feed.path,
            { offset = at, length = MAX_BYTES }))
        if not data then
            return if err then err.message else "the frames file cannot be read", if err then err.code else nil
        end
        local bytes = data.bytes
        local n = buffer.len(bytes)
        local pos = 0
        if not header then
            local text = buffer.readstring(bytes, 0, n)
            local nl = string.find(text, "\n", 1, true)
            if not nl then
                return "the frames file has no header line in its first MiB"
            end
            local line = string.sub(text, 1, nl - 1)
            local function field(name: string): number?
                return tonumber(string.match(line, '"' .. name .. '"%s*:%s*([%d%.]+)'))
            end
            header = { fps = field("fps"), width = field("width"), height = field("height"), frames = field("frames") }
            if not (header.fps and header.width and header.height and header.frames) or header.frames < 1 then
                return "the frames file has no valid header"
            end
            if header.width ~= feed.width or header.height ~= feed.height then
                return `the frames file has {header.width}x{header.height} dots, not the frame_size {feed.width}x{feed.height}`
            end
            pos = nl
        end
        while #offsets < header.frames and pos + 4 <= n do
            local len = buffer.readu32(bytes, pos)
            if pos + 4 + len > n then
                break
            end
            table.insert(offsets, at + pos)
            pos += 4 + len
        end
        if #offsets >= header.frames then
            offsets[header.frames + 1] = at + pos
            break
        end
        if at + n >= data.size then
            return "the frames file ends before its last frame"
        end
        if pos == 0 then
            return "a frame record of the frames file is over 1 MiB"
        end
        at += pos
    end
    feed.fps = header.fps
    feed.frames = header.frames
    feed.offsets = offsets
    feed.start = math.clamp(math.floor(feed.startSeconds * header.fps), 0, header.frames - 1)
    feed.next = feed.start
    feed.ready = true
    return nil
end

-- Reads up to feed.batch frames from frame FIRST into feed.pool, inflated.
local function readPool(feed, first: number): boolean
    local count = math.min(feed.batch, feed.frames - first)
    if count <= 0 then
        return false
    end
    local from, to = feed.offsets[first + 1], feed.offsets[first + count + 1]
    local data, err = afterglow.await(afterglow.read_bytes("bad-apple-frames", feed.path, {
        offset = from, length = to - from, inflate = "zlib", records = "u32le", max_output = count * feed.packed,
    }))
    feed.reads += 1
    if not data or (data.records or 0) < 1 then
        feed.error = if err then err.message else "a read of the frames file gave no frame"
        return false
    end
    feed.pool = { first = first, count = data.records, bytes = data.bytes }
    return true
end

-- The graph_frame that writes the next frames into their slots, up to AHEAD
-- frames after WANT, at most one pool (1 MiB) in one call. Gives nil when
-- there is nothing to write.
local function feedFrames(feed, want: number)
    if want >= feed.frames then
        return nil
    end
    if feed.next < want then
        -- The GPU is past the frames that the script wrote (the pane did not
        -- show, or the script was late). Go on from the frame that it wants.
        feed.skipped += want - feed.next
        feed.next = want
    end
    local last = math.min(want + AHEAD, feed.frames - 1)
    if feed.next > last then
        return nil
    end
    local pool = feed.pool
    if not pool or feed.next < pool.first or feed.next >= pool.first + pool.count then
        if not readPool(feed, feed.next) or feed.ended then
            return nil
        end
        pool = feed.pool
    end
    last = math.min(last, pool.first + pool.count - 1)
    local slotBytes, packed = feed.slotBytes, feed.packed
    local writes = {}
    local f = feed.next
    while f <= last do
        local slot = f % graph.SLOTS
        local n = math.min(last - f + 1, graph.SLOTS - slot)
        local data = buffer.create(n * slotBytes)
        for k = 0, n - 1 do
            buffer.writeu32(data, k * slotBytes, f + k + 1)
            buffer.copy(data, k * slotBytes + graph.HEADER, pool.bytes, (f + k - pool.first) * packed, packed)
        end
        table.insert(writes, { buffer = "video", offset = slot * slotBytes, data = data })
        f += n
    end
    feed.written += last - feed.next + 1
    feed.next = last + 1
    return afterglow.graph_frame(feed.graph, { writes = writes })
end

local function specOf(feed, view: string, mix: number?)
    return graph.specFor(view, { width = feed.width, height = feed.height, values = feed.values, mix = mix })
end

-- The resources that a graph_update started again as zeros.
local function resetText(made): string
    local reset = (made and made.reset) or {}
    return `targets [{table.concat(reset.targets or {}, " ")}] buffers [{table.concat(reset.buffers or {}, " ")}]`
end

-- --flip-at: the flat view until the GPU sees signal 2, then a crossfade
-- that the script raises over fade_time, then the field alone. Each step is
-- a graph_update, so the ring, the boxes, the sparks and the trails stay.
local function flipStep(feed, ev, effects)
    if feed.phase == "flat" and feed.flipped then
        feed.phase = "updating"
        local made, err = afterglow.await(afterglow.graph_update(feed.graph, specOf(feed, "crossfade", 0)))
        if not made then
            feed.phase = "failed"
            feed.error = "graph_update: " .. (if err then err.message else "no reason")
            return
        end
        feed.views ..= " > crossfade"
        feed.resets ..= " crossfade: " .. resetText(made)
        feed.phase = "fading"
        feed.mix = 0
        feed.flipClock = feed.clock
    elseif feed.phase == "fading" then
        feed.mix = math.min(feed.mix + ev.delta / feed.fadeTime, 1)
        table.insert(effects, afterglow.graph_frame(feed.graph, { uniforms = { mix = feed.mix } }))
        if feed.mix >= 1 then
            feed.phase = "settle"
        end
    elseif feed.phase == "settle" then
        feed.phase = "updating"
        local made, err = afterglow.await(afterglow.graph_update(feed.graph, specOf(feed, "mesh")))
        if not made then
            feed.phase = "failed"
            feed.error = "graph_update: " .. (if err then err.message else "no reason")
            return
        end
        feed.views ..= " > mesh"
        feed.resets ..= " mesh: " .. resetText(made)
        feed.phase = "done"
    end
end

local function step(feed, ev)
    feed.clock += ev.delta or 0
    feed.steps = ev.frame or feed.steps
    if not feed.ready then
        -- The player makes the frames file on its first run: wait for it.
        if feed.clock < feed.retry then
            return nil
        end
        feed.retry = feed.clock + 0.25
        -- io_error: the file is not there yet.
        local err, code = loadIndex(feed)
        if err and (feed.exists or code ~= "io_error") then
            feed.error = err
        end
        if not feed.ready then
            return nil
        end
    end
    local want = feed.start
    local state = ev.readback and ev.readback.state
    if state and buffer.len(state) >= graph.READBACK then
        local w = buffer.readu32(state, 0)
        if w > 0 then
            want = w - 1
        end
        feed.shown = buffer.readu32(state, 4)
        feed.cuts = buffer.readu32(state, 12)
        feed.flipped = buffer.readu32(state, 16) ~= 0
        feed.misses = buffer.readu32(state, 20)
    end
    local effects = {}
    if feed.flipAt then
        flipStep(feed, ev, effects)
        if feed.ended then
            return nil
        end
    end
    local write = feedFrames(feed, want)
    if write and not feed.ended then
        table.insert(effects, write)
    end
    return effects
end

function script.on_graph_frame(ev)
    local feed = feeds[ev.graph]
    if not feed or feed.busy or feed.ended then
        return nil
    end
    feed.busy = true
    local effects = step(feed, ev)
    feed.busy = false
    return effects
end

function script.on_graph_state(ev)
    local feed = feeds[ev.graph]
    if feed and ev.state == "ended" then
        feed.ended = true
        feeds[ev.graph] = nil
    elseif feed and ev.state == "reset" then
        -- The window freed the buffers: write the ring again from the frame
        -- that the GPU wants.
        feed.next = 0
    end
    return nil
end

-- The graph of the run, or nil and the reason why the run uses the packs.
local function startGraph(cache: string, target, mode: string, flipAt: number, pargs: { string })
    local caps = afterglow.await(afterglow.graph_caps(target))
    if not caps or not caps.compute then
        return nil, "the device has no compute passes"
    end
    local frameSize = tostring(config.frame_size or "480x360")
    local w, h = string.match(string.lower(frameSize), "^(%d+)x(%d+)$")
    local width, height = tonumber(w), tonumber(h)
    if not width or not height or width < 1 or height < 1 then
        return nil, "frame_size is not WxH"
    end
    local slotBytes = graph.slotBytes(width, height)
    if slotBytes * graph.SLOTS > 33554432 or slotBytes > MAX_BYTES then
        return nil, "frame_size is too large for the ring of frames"
    end
    local probe = afterglow.await(afterglow.exec("bad-apple-frames-path", {
        tostring(config.python or "python3"), assets.player, "--video", expand(tostring(config.video or "")),
        "--cache", cache, "--frame-size", frameSize, "--frames-path",
    }, { timeout_ms = 10000 }))
    local found = probe and probe.exit_code == 0 and probe.stdout
        and string.match(probe.stdout, '"path"%s*:%s*"([^"]+)"')
    if not found then
        return nil, "the player did not name the frames file"
    end

    local own = if mode == "2d" then config.flat else config.mesh
    local values = graphValues(mode, own)
    values.flip = if mode == "flip" then (if flipAt >= 0 then 2 else 1) else 0
    local feed = {
        path = found, exists = string.find(probe.stdout, '"exists"%s*:%s*true') ~= nil,
        width = width, height = height, packed = graph.frameBytes(width, height), slotBytes = slotBytes,
        batch = math.min(48, MAX_BYTES // slotBytes),
        startSeconds = math.max(tonumber(optionOf(pargs, "--start")) or 0, 0),
        values = values, flipAt = mode == "flip" and flipAt >= 0,
        fadeTime = math.clamp(tonumber(values.fade_time) or 0.35, 0.05, 3),
        ready = false, ended = false, busy = false, clock = 0, retry = 0,
        reads = 0, written = 0, skipped = 0, misses = 0, cuts = 0, flipped = false, mix = 0, shown = 0, steps = 0,
        phase = "flat", views = "", resets = "",
    }
    if feed.exists then
        -- The index before the graph, so the first call of on_graph_frame
        -- can write frames at once.
        local err = loadIndex(feed)
        if err then
            return nil, err
        end
    end
    local view = if mode == "2d" then "2d" elseif mode == "mesh" then "mesh"
        elseif feed.flipAt then "2d" else "crossfade"
    feed.views = view
    local made, err = afterglow.await(afterglow.graph(target, specOf(feed, view)))
    if not made then
        return nil, "the render graph did not start (" .. (if err then err.message else "no reason") .. ")"
    end
    feed.graph = made.graph
    feeds[made.graph] = feed
    return feed, nil
end

local function graphStats(feed): string
    local text = `Graph: {feed.views}, {feed.written} frames written in {feed.reads} reads, {feed.misses} frames late, `
        .. `{feed.skipped} skipped, {feed.cuts} cuts, last frame {feed.shown - 1} on the GPU, `
        .. `{feed.steps} steps in {string.format("%.1f", feed.clock)} s.`
    if feed.resets ~= "" then
        text ..= ` Started as zeros:{feed.resets}.`
    end
    if feed.error then
        text ..= ` Error: {feed.error}.`
    end
    return text .. "\n"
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
    -- exec, not read_bytes: test -f also refuses a directory and a missing file the same way.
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
    local signals = tostring(config.signals or "all")
    local argv = { tostring(config.python or "python3"), assets.player,
        "--video", video,
        "--cache", cache,
        "--frame-size", tostring(config.frame_size or "480x360"),
        "--mpv", tostring(config.mpv or "mpv"),
        "--ffmpeg", tostring(config.ffmpeg or "ffmpeg"),
        "--volume", tostring(math.floor(tonumber(config.volume) or 100)),
        "--signals", signals }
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
    signals = optionOf(pargs, "--signals") or signals

    afterglow.await(afterglow.signal(target, 3, 0))

    -- A render graph needs compute, the frame of each signal 0 (--signals
    -- all) and the frames file (files.read). Else the packs, as before.
    local feed, why = nil, nil
    local permissions = afterglow.host and afterglow.host.permissions or {}
    if afterglow.graph_caps == nil or afterglow.graph_frame == nil then
        why = "this Afterglow has no render graphs for scripts"
    elseif signals ~= "all" then
        why = "--signals " .. signals .. " sends no frame numbers"
    elseif not table.find(permissions, "files.read") then
        why = "the package has no files.read permission"
    else
        feed, why = startGraph(cache, target, mode, flipAt, pargs)
    end

    local pushed = nil
    if not feed then
        local pack, values
        if mode == "2d" then
            pack, values = "bad-apple.flat", packValues(config.flat, { active = 1 })
        else
            local flip = mode == "flip" and (flipAt >= 0 and 2 or 1) or 0
            pack, values = "bad-apple.mesh", packValues(config.mesh, { active = 1, flip = flip })
        end
        local made, err = afterglow.await(afterglow.push_shader(target, pack, values))
        if made then
            pushed = made.instance
        else
            afterglow.await(afterglow.output_error(ev, "bad-apple: the shader pack did not load ("
                .. (err and err.message or "no reason") .. "); playing without it\n"))
        end
        if why and afterglow.graph_caps ~= nil then
            afterglow.await(afterglow.output(ev, "bad-apple: playing with the shader pack, not a render graph: " .. why .. "\n"))
        end
    end

    local result, oerr = afterglow.await(afterglow.overlay(target, argv, {
        title = "Bad Apple",
        capture = "none",
        env = { BAD_APPLE_PANE = tostring(target.id) },
    }))

    -- Release the pack, also after a cancel. The graph ends with the run.
    if pushed then
        afterglow.await(afterglow.release_shader(target, pushed))
    end
    if feed then
        feed.ended = true
        if feed.graph then
            feeds[feed.graph] = nil
        end
    end

    local out = {}
    local stats = afterglow.await(afterglow.exec("bad-apple-stats", { "cat", cache .. "/last-run.json" }, { timeout_ms = 5000 }))
    if stats and stats.exit_code == 0 and stats.stdout then
        local text = stats.stdout
        if string.sub(text, -1) ~= "\n" then
            text ..= "\n"
        end
        table.insert(out, afterglow.output(ev, text))
    end
    if feed then
        table.insert(out, afterglow.output(ev, graphStats(feed)))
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
