-- Bluetooth control through com.lab126.btfd.
--
-- The Kindle's Bluetooth daemon is reachable over lipc, and KOReader already
-- ships the binding for it: libopenlipclua, the same one
-- frontend/device/kindle/device.lua uses for the whole Wi-Fi stack. Its handles
-- read and write scalars *and* read hasharray properties, so one
-- open_no_name() handle covers everything here - no service name to register,
-- so nothing to collide with KOReader's own lipc clients or with a second
-- instance of ourselves. KinAMP-minimal opens its handle the same way
-- (LipcOpenNoName in cli_player.cpp).
--
-- Nothing in this file draws anything. Every operation that waits on the radio
-- takes a callback and polls on a UIManager timer: BTenable returns immediately
-- and the radio needs a second or two to follow, and a blocking wait would stop
-- KOReader's event loop dead.
--
-- btfd's properties are undocumented (see KOREADER-BT-ANALYSIS-AND-PLAN.md).
-- Semantics verified on-device:
--
--   BTenable            "1:1" / "0:1"   turn the radio on / off
--   BTstate             1 / 0           radio up / down
--   ensureBTconnection  1 / 0           inhibit the 20 minute idle disconnect
--   ListPaired          hasharray       paired devices
--   ListConnected       hasharray       of those, whichever is connected now
--   BTconnectedDevName  string          its name
--   Connect / Disconnect  MAC           act on one device
--
-- The hash key names inside ListPaired are *not* known and differ between
-- firmware versions as far as anyone can tell, so they're discovered at read
-- time instead of hardcoded (see normalise()). The raw shape is logged once per
-- property, so it can be read out of kinamp.log if the guesswork ever misses.
--
-- The thing to know about ensureBTconnection is that btfd only reads it when
-- the radio initialises. Writing it to a radio that's already up sets a value
-- nothing will look at again, which is why the stock sequence puts a radio
-- cycle around the write: startkinamp.sh takes the radio down, then
-- music_player.cpp sets the flag and brings it back up. Everything here that
-- raises the flag raises it with the radio down. See armKeepalive().
--
-- We don't own the flag: KinAMP-minimal raises it for its own lifetime whenever
-- it plays something (cli_player.cpp), and it's not our place to lower it under
-- a daemon that's still playing. We only move it as part of a radio transition,
-- either one the user asked for or the one a starting daemon needs, where the
-- radio is going away regardless.

local UIManager = require("ui/uimanager")
local Device = require("device")
local Backend = require("kinamp_backend")

local BTFD = "com.lab126.btfd"

-- Radio transitions. Turning the radio on takes a couple of seconds on a good
-- day; the timeout is generous because the alternative to waiting is telling
-- the user it failed when it hadn't.
local STATE_POLL = 0.5
local STATE_TIMEOUT = 12

-- Connecting has to reach the device, so it gets longer and is looked at less
-- often - each check is a hasharray round trip.
local CONNECT_POLL = 1
local CONNECT_TIMEOUT = 15

local BT = {
    -- Set while a radio transition is in flight, so a second tap on the
    -- checkbox can't start a competing sequence.
    busy = false,
}

-- True once ensureBTconnection has been written with the radio down *and* the
-- radio has come back up on top of it, which is the only way btfd takes it.
-- The flag is write-only, so this is the only record there is, and it's per
-- session on purpose: a radio that went down and came back up without us is one
-- we have to assume dropped the flag.
local keepalive_armed = false

-- The lipc handle

local handle
local handle_tried = false

-- Opened on first use and held for the plugin's lifetime, rather than opened
-- per call: the device dialog refreshes, and this module stays loaded across
-- the plugin teardown that a file manager <-> reader switch causes. Returns nil
-- off-device and on anything without libopenlipclua.
local function get_handle()
    if handle then return handle end
    if handle_tried then return nil end
    handle_tried = true

    local ok, lipc = pcall(require, "libopenlipclua")
    if not ok or not lipc then
        Backend.log("BT: no libopenlipclua, Bluetooth control unavailable")
        return nil
    end

    local opened
    ok, opened = pcall(lipc.open_no_name)
    if not ok or not opened then
        Backend.log("BT: could not open a lipc handle: " .. tostring(opened))
        return nil
    end

    handle = opened
    return handle
end

-- Drops the handle. The properties we set are btfd's and outlive it.
function BT.close()
    if not handle then return end
    pcall(handle.close, handle)
    handle = nil
    -- handle_tried stays set: if opening worked once it will work again, and if
    -- it never did there's no point retrying on the way out.
end

-- Property access. The binding raises on a lipc error rather than returning a
-- code, so every call is wrapped: a property btfd doesn't have, or doesn't have
-- on this firmware, has to degrade to "unknown" and never take KOReader down
-- from a button callback or a poll timer.

local function get_int(prop)
    local h = get_handle()
    if not h then return nil end
    local ok, value = pcall(h.get_int_property, h, BTFD, prop)
    if not ok then
        Backend.log("BT: reading " .. prop .. " failed: " .. tostring(value))
        return nil
    end
    return value
end

local function get_str(prop)
    local h = get_handle()
    if not h then return nil end
    local ok, value = pcall(h.get_string_property, h, BTFD, prop)
    if not ok then
        Backend.log("BT: reading " .. prop .. " failed: " .. tostring(value))
        return nil
    end
    return value
end

local function set_int(prop, value)
    local h = get_handle()
    if not h then return false end
    local ok, err = pcall(h.set_int_property, h, BTFD, prop, value)
    if not ok then
        Backend.log(string.format("BT: %s = %s (int) failed: %s", prop, tostring(value), tostring(err)))
    end
    return ok
end

local function set_str(prop, value)
    local h = get_handle()
    if not h then return false end
    local ok, err = pcall(h.set_string_property, h, BTFD, prop, value)
    if not ok then
        Backend.log(string.format("BT: %s = %s (str) failed: %s", prop, tostring(value), tostring(err)))
    end
    return ok
end

-- Device lists

-- Not anchored: some firmwares hand back "AA:BB:CC:DD:EE:FF" on its own, others
-- wrap it in something longer.
local MAC_PATTERN = "%x%x:%x%x:%x%x:%x%x:%x%x:%x%x"

-- Tried in order before falling back to scanning every value. These are
-- guesses; the fallback is what actually has to work.
local MAC_KEYS = { "mac", "address", "addr", "bdaddr", "bd_addr", "btaddr", "device" }
local NAME_KEYS = { "name", "devname", "dev_name", "device_name", "alias",
                    "friendly_name", "displayName", "title" }

-- Reads a hasharray property into a list of key/value tables, or nil if it
-- couldn't be read. Both hasharrays are destroyed on every path including the
-- error ones: they're C allocations nothing else will come back for.
local function read_list(prop)
    local h = get_handle()
    if not h then return nil end

    local ok, ha_in = pcall(h.new_hasharray, h)
    if not ok or not ha_in then
        Backend.log("BT: could not allocate a hasharray for " .. prop)
        return nil
    end

    -- An empty hasharray goes in because we're only reading.
    local got, ha_out = pcall(h.access_hash_property, h, BTFD, prop, ha_in)
    if not got or not ha_out then
        Backend.log("BT: reading " .. prop .. " failed: " .. tostring(ha_out))
        pcall(ha_in.destroy, ha_in)
        return nil
    end

    local parsed, entries = pcall(ha_out.to_table, ha_out)
    -- Guard against the binding handing back the very hasharray we passed in,
    -- which would make this a double free.
    if ha_out ~= ha_in then pcall(ha_out.destroy, ha_out) end
    pcall(ha_in.destroy, ha_in)

    if not parsed then
        Backend.log("BT: could not convert " .. prop .. ": " .. tostring(entries))
        return nil
    end
    return entries or {}
end

-- One log line per property per session: enough to read the real key names out
-- of kinamp.log, not enough to fill it.
local shape_logged = {}

local function log_shape(prop, entries)
    if shape_logged[prop] then return end
    shape_logged[prop] = true
    if #entries == 0 then
        Backend.log("BT: " .. prop .. " is empty")
        return
    end
    for i, entry in ipairs(entries) do
        local parts = {}
        for key, value in pairs(entry) do
            parts[#parts + 1] = tostring(key) .. "=" .. tostring(value)
        end
        table.sort(parts)
        Backend.log(string.format("BT: %s[%d] %s", prop, i, table.concat(parts, " ")))
    end
end

-- Pulls a MAC and a display name out of one hash, whatever it calls them.
local function normalise(entry)
    if type(entry) ~= "table" then return nil end

    local mac
    for _, key in ipairs(MAC_KEYS) do
        local value = entry[key]
        if type(value) == "string" then
            mac = value:match(MAC_PATTERN)
            if mac then break end
        end
    end
    if not mac then
        -- No key we recognised: take the first value that looks like a MAC.
        for _, value in pairs(entry) do
            if type(value) == "string" then
                mac = value:match(MAC_PATTERN)
                if mac then break end
            end
        end
    end
    if not mac then return nil end

    local name
    for _, key in ipairs(NAME_KEYS) do
        local value = entry[key]
        if type(value) == "string" and value ~= "" and not value:match(MAC_PATTERN) then
            name = value
            break
        end
    end
    if not name then
        -- Longest string that isn't the address: a device name is the only free
        -- text in these records, and the only long one.
        for _, value in pairs(entry) do
            if type(value) == "string" and value ~= "" and not value:match(MAC_PATTERN) then
                if not name or #value > #name then name = value end
            end
        end
    end

    return { mac = mac, name = name or mac, raw = entry }
end

local function device_list(prop)
    local entries = read_list(prop)
    if not entries then return nil end
    log_shape(prop, entries)

    local devices = {}
    for _, entry in ipairs(entries) do
        local device = normalise(entry)
        if device then devices[#devices + 1] = device end
    end
    return devices
end

-- Paired devices, whether or not they're in range.
function BT.getPaired() return device_list("ListPaired") end

-- Whichever paired devices are connected right now (usually one, often none).
function BT.getConnected() return device_list("ListConnected") end

-- Cheaper than getConnected(), and works even if the key guessing above misses.
function BT.getConnectedName()
    local name = get_str("BTconnectedDevName")
    if name == "" then return nil end
    return name
end

-- Connected MACs, lowercased, for marking up a list of paired devices.
function BT.getConnectedSet()
    local connected = {}
    for _, device in ipairs(BT.getConnected() or {}) do
        connected[device.mac:lower()] = true
    end
    return connected
end

-- Radio state

-- 1 with the radio up, 0 with it down (verified on-device).
function BT.getState() return get_int("BTstate") end

-- true/false, or nil when btfd won't say.
function BT.isOn()
    local state = BT.getState()
    if state == nil then return nil end
    return state ~= 0
end

-- True when there's a btfd on this device that answers us. False on the desktop
-- and on anything whose Bluetooth isn't btfd's (the 11th generation devices
-- drive libace_bt instead), which is what keeps the Bluetooth entries out of
-- the menu there rather than showing dead ones.
function BT.available()
    if not get_handle() then return false end
    return BT.getState() ~= nil
end

-- The 20 minute idle disconnect inhibitor. Documented as a string property, but
-- the working stock sequence sets it with lipc-set-prop -i and so does the GTK
-- player; int first, string as a fallback in case a firmware disagrees.
function BT.setEnsure(on)
    local value = on and 1 or 0
    if set_int("ensureBTconnection", value) then return true end
    return set_str("ensureBTconnection", tostring(value))
end

-- The radio itself. The second field of the value is undocumented; the stock
-- interface always sends 1 and so do we.
function BT.setRadio(on)
    return set_str("BTenable", on and "1:1" or "0:1")
end

-- Polls BTstate until it reaches `target`, or gives up.
local function await_state(target, done_cb)
    local deadline = os.time() + STATE_TIMEOUT
    local function poll()
        if BT.getState() == target then
            done_cb(true)
        elseif os.time() >= deadline then
            Backend.log("BT: radio did not reach state " .. tostring(target))
            done_cb(false, "timeout")
        else
            UIManager:scheduleIn(STATE_POLL, poll)
        end
    end
    UIManager:scheduleIn(STATE_POLL, poll)
end

-- Turns the radio on or off, keepalive flag and all. done_cb gets (true) or
-- (false, reason).
--
-- The flag is written first, while the radio is still down, because that's the
-- only point btfd will take it. Turning the radio on is therefore the one
-- moment the keepalive can be armed for free: the radio is coming up anyway, so
-- there's no cycle and nothing audible. Arming it at any other time costs a
-- cycle - see armKeepalive().
function BT.setEnabled(on, done_cb)
    done_cb = done_cb or function() end

    if not get_handle() then return done_cb(false, "unavailable") end
    if BT.busy then return done_cb(false, "busy") end

    local target = on and 1 or 0
    local state = BT.getState()
    if state == nil then return done_cb(false, "unavailable") end
    if state == target then
        -- Already there. The write still goes out - it costs nothing and it
        -- lowers a flag stranded by a killed player - but it can't arm
        -- anything: btfd is past the point where it would read it.
        BT.setEnsure(on)
        if not on then keepalive_armed = false end
        return done_cb(true)
    end

    BT.busy = true
    BT.setEnsure(on)
    if not BT.setRadio(on) then
        BT.busy = false
        return done_cb(false, "write failed")
    end

    await_state(target, function(ok, err)
        BT.busy = false
        if ok then
            -- The flag went down before the radio did and up before it came
            -- back, so this transition is the one btfd reads it on.
            keepalive_armed = on
        end
        if ok and on then
            -- btfd reconnects the last device by itself most of the time; this
            -- is for when it doesn't, and costs nothing when it already has.
            local last = BT.getLastDevice()
            if last and last.mac and not BT.getConnectedName() then
                BT.connect(last.mac)
            end
        end
        done_cb(ok, err)
    end)
end

-- Makes sure the keepalive is one btfd has actually taken, cycling the radio if
-- that's what it costs. Returns true if it finished synchronously, false if a
-- cycle is in flight; done_cb gets (true) or (false, reason), always.
--
-- This is the whole stock startup sequence and the reason it exists: the flag
-- only takes at radio-init, so a player that starts against an already-running
-- radio gets no keepalive at all and loses the device twenty minutes later.
-- startkinamp.sh solves it by taking the radio down (BTenable 0:1) before the
-- GTK player comes up and sets the flag and raises the radio again. The KOReader
-- path has no such script, so it's done here, with the script's sleep 1 replaced
-- by waiting for BTstate to actually reach 0.
--
-- Called as a daemon is starting, which is where the cycle costs least: the
-- link goes for several seconds and there's no audio yet to cut into. At most
-- once per session, since after the first the flag is latched.
--
-- Like the GTK player, this ends with the radio *on* even if it started off:
-- Bluetooth is the only way sound leaves the device, so a player starting
-- against a dead radio would just be silent.
function BT.armKeepalive(done_cb)
    done_cb = done_cb or function() end

    if not get_handle() then done_cb(false, "unavailable") return true end

    local state = BT.getState()
    if state == nil then done_cb(false, "unavailable") return true end
    if BT.busy then done_cb(false, "busy") return true end

    if state ~= 0 and keepalive_armed then
        -- Latched already and the radio hasn't been down since. Cycling again
        -- would drop the link for nothing.
        done_cb(true)
        return true
    end

    if state == 0 then
        -- Down already, which is the state the flag wants writing in: no cycle
        -- needed, just the second half of the sequence.
        BT.setEnabled(true, done_cb)
        return false
    end

    -- Up, and not armed. Take it down first; setEnabled then writes the flag
    -- into the gap and brings it back.
    BT.busy = true
    if not BT.setRadio(false) then
        BT.busy = false
        done_cb(false, "write failed")
        return true
    end
    await_state(0, function(ok)
        BT.busy = false
        if not ok then
            -- Leave the radio to btfd rather than trying to undo half a cycle:
            -- a radio that won't go down is one we understand too little of.
            done_cb(false, "timeout")
            return
        end
        BT.setEnabled(true, done_cb)
    end)
    return false
end

-- Connecting

-- Asks btfd to connect a paired device. done_cb gets (true, name) or
-- (false, reason).
--
-- The write succeeds whether or not the device is switched on and in range - it
-- is a request, not a result - so the outcome has to be read back off
-- ListConnected. Without a callback this is fire and forget, which is what the
-- reconnect in setEnabled() wants.
function BT.connect(mac, done_cb)
    if not mac then
        if done_cb then done_cb(false, "no address") end
        return
    end
    if not set_str("Connect", mac) then
        if done_cb then done_cb(false, "write failed") end
        return
    end
    if not done_cb then return end

    local wanted = mac:lower()
    local deadline = os.time() + CONNECT_TIMEOUT
    local function poll()
        if BT.getConnectedSet()[wanted] then
            done_cb(true, BT.getConnectedName())
        elseif os.time() >= deadline then
            Backend.log("BT: " .. mac .. " did not connect")
            done_cb(false, "timeout")
        else
            UIManager:scheduleIn(CONNECT_POLL, poll)
        end
    end
    UIManager:scheduleIn(CONNECT_POLL, poll)
end

-- Disconnecting is prompt, so this waits far less patiently than connecting.
function BT.disconnect(mac, done_cb)
    if not mac then
        if done_cb then done_cb(false, "no address") end
        return
    end
    if not set_str("Disconnect", mac) then
        if done_cb then done_cb(false, "write failed") end
        return
    end
    if not done_cb then return end

    local wanted = mac:lower()
    local deadline = os.time() + STATE_TIMEOUT
    local function poll()
        if not BT.getConnectedSet()[wanted] then
            done_cb(true)
        elseif os.time() >= deadline then
            done_cb(false, "timeout")
        else
            UIManager:scheduleIn(STATE_POLL, poll)
        end
    end
    UIManager:scheduleIn(STATE_POLL, poll)
end

-- Last device we were on. Kept in KOReader's settings rather than .kinamp.conf,
-- which is shared with the two C++ players: they parse it as integer keys only,
-- and a MAC is neither integer nor any of their business.

function BT.getLastDevice()
    if not G_reader_settings then return nil end
    local mac = G_reader_settings:readSetting("kinamp_bt_last_mac")
    if not mac then return nil end
    return { mac = mac, name = G_reader_settings:readSetting("kinamp_bt_last_name") or mac }
end

function BT.setLastDevice(mac, name)
    if not G_reader_settings or not mac then return end
    G_reader_settings:saveSetting("kinamp_bt_last_mac", mac)
    G_reader_settings:saveSetting("kinamp_bt_last_name", name)
end

-- ============================================================================
-- Kobo D-Bus backend (com.kobo.mtk.bluedroid on MTK, org.bluez on older Kobos)
-- ============================================================================
if Device:isKobo() then
    local kobo_dest
    local kobo_is_mtk = false
    local kobo_probed = false

    local function run_cmd(cmd)
        local p = io.popen(cmd .. " 2>/dev/null")
        if not p then return nil end
        local out = p:read("*a")
        local ok = p:close()
        return ok and out or nil
    end

    local function probe_kobo_dbus()
        if kobo_probed then return kobo_dest ~= nil end
        kobo_probed = true
        for _, candidate in ipairs({
            { dest = "com.kobo.mtk.bluedroid", mtk = true },
            { dest = "org.bluez", mtk = false },
        }) do
            local out = run_cmd(string.format(
                "dbus-send --system --print-reply --dest=%s /org/bluez/hci0 "
                    .. "org.freedesktop.DBus.Properties.Get string:org.bluez.Adapter1 string:Powered",
                candidate.dest
            ))
            if out and out:match("boolean%s+%a+") then
                kobo_dest = candidate.dest
                kobo_is_mtk = candidate.mtk
                Backend.log("BT: using Kobo D-Bus service " .. kobo_dest)
                return true
            end
        end
        Backend.log("BT: no Kobo D-Bus Bluetooth service found")
        return false
    end

    local function kobo_get_devices(filter_connected)
        if not probe_kobo_dbus() then return nil end
        local out = run_cmd(string.format(
            "dbus-send --system --print-reply --dest=%s / org.freedesktop.DBus.ObjectManager.GetManagedObjects",
            kobo_dest
        ))
        if not out then return nil end

        local devices = {}
        local cur_mac, cur_name, cur_alias, cur_paired, cur_connected
        local in_dev = false

        local function flush()
            if in_dev and cur_mac and (cur_paired or cur_connected) then
                if not filter_connected or cur_connected then
                    devices[#devices + 1] = {
                        mac = cur_mac,
                        name = cur_name or cur_alias or cur_mac,
                    }
                end
            end
            cur_mac, cur_name, cur_alias, cur_paired, cur_connected = nil, nil, nil, false, false
        end

        for line in out:gmatch("[^\r\n]+") do
            local path = line:match('object path "([^"]+)"')
            if path then
                flush()
                in_dev = path:match("^/org/bluez/hci%d+/dev_") ~= nil
            elseif in_dev then
                local key = line:match('string "([^"]+)"')
                if key == "Address" then
                    cur_name = cur_name -- keep
                    in_dev = "Address"
                elseif key == "Name" then
                    in_dev = "Name"
                elseif key == "Alias" then
                    in_dev = "Alias"
                elseif key == "Paired" then
                    in_dev = "Paired"
                elseif key == "Connected" then
                    in_dev = "Connected"
                elseif in_dev == "Address" then
                    cur_mac = line:match('string "([^"]+)"') or cur_mac
                    in_dev = true
                elseif in_dev == "Name" then
                    cur_name = line:match('string "([^"]+)"') or cur_name
                    in_dev = true
                elseif in_dev == "Alias" then
                    cur_alias = line:match('string "([^"]+)"') or cur_alias
                    in_dev = true
                elseif in_dev == "Paired" then
                    local b = line:match("boolean (%a+)")
                    if b then cur_paired = (b == "true") end
                    in_dev = true
                elseif in_dev == "Connected" then
                    local b = line:match("boolean (%a+)")
                    if b then cur_connected = (b == "true") end
                    in_dev = true
                end
            end
        end
        flush()
        return devices
    end

    function BT.close() end

    function BT.available()
        return probe_kobo_dbus()
    end

    function BT.getState()
        if not probe_kobo_dbus() then return nil end
        local out = run_cmd(string.format(
            "dbus-send --system --print-reply --dest=%s /org/bluez/hci0 "
                .. "org.freedesktop.DBus.Properties.Get string:org.bluez.Adapter1 string:Powered",
            kobo_dest
        ))
        if not out then return nil end
        if out:match("boolean%s+true") then return 1 end
        if out:match("boolean%s+false") then return 0 end
        return nil
    end

    function BT.isOn()
        local state = BT.getState()
        if state == nil then return nil end
        return state ~= 0
    end

    function BT.getPaired() return kobo_get_devices(false) end
    function BT.getConnected() return kobo_get_devices(true) end

    function BT.getConnectedName()
        local devs = BT.getConnected()
        if devs and devs[1] then return devs[1].name end
        return nil
    end

    function BT.getConnectedSet()
        local connected = {}
        for _, dev in ipairs(BT.getConnected() or {}) do
            connected[dev.mac:lower()] = true
        end
        return connected
    end

    function BT.setRadio(on)
        if not probe_kobo_dbus() then return false end
        local val = on and "true" or "false"
        if kobo_is_mtk and on then
            os.execute("dbus-send --system --print-reply --dest=com.kobo.mtk.bluedroid / com.kobo.bluetooth.BluedroidManager1.On >/dev/null 2>&1")
        end
        local ok = os.execute(string.format(
            "dbus-send --system --print-reply --dest=%s /org/bluez/hci0 "
                .. "org.freedesktop.DBus.Properties.Set string:org.bluez.Adapter1 string:Powered variant:boolean:%s >/dev/null 2>&1",
            kobo_dest, val
        ))
        if kobo_is_mtk and not on then
            os.execute("dbus-send --system --print-reply --dest=com.kobo.mtk.bluedroid / com.kobo.bluetooth.BluedroidManager1.Off >/dev/null 2>&1")
        end
        return ok == 0 or ok == true
    end

    function BT.setEnabled(on, done_cb)
        done_cb = done_cb or function() end
        if not probe_kobo_dbus() then return done_cb(false, "unavailable") end
        if BT.busy then return done_cb(false, "busy") end

        local target = on and 1 or 0
        if BT.getState() == target then
            return done_cb(true)
        end

        BT.busy = true
        if not BT.setRadio(on) then
            BT.busy = false
            return done_cb(false, "write failed")
        end

        local deadline = os.time() + STATE_TIMEOUT
        local function poll()
            if BT.getState() == target then
                BT.busy = false
                if on then
                    local last = BT.getLastDevice()
                    if last and last.mac and not BT.getConnectedName() then
                        BT.connect(last.mac)
                    end
                end
                done_cb(true)
            elseif os.time() >= deadline then
                BT.busy = false
                done_cb(false, "timeout")
            else
                UIManager:scheduleIn(STATE_POLL, poll)
            end
        end
        UIManager:scheduleIn(STATE_POLL, poll)
    end

    function BT.armKeepalive(done_cb)
        done_cb = done_cb or function() end
        if not probe_kobo_dbus() then done_cb(false, "unavailable") return true end
        if BT.isOn() then
            done_cb(true)
            return true
        end
        BT.setEnabled(true, done_cb)
        return false
    end

    local function mac_to_path(mac)
        return "/org/bluez/hci0/dev_" .. mac:upper():gsub(":", "_")
    end

    function BT.connect(mac, done_cb)
        if not mac or not probe_kobo_dbus() then
            if done_cb then done_cb(false, mac and "unavailable" or "no address") end
            return
        end
        os.execute(string.format(
            "dbus-send --system --print-reply --dest=%s %s org.bluez.Device1.Connect >/dev/null 2>&1 &",
            kobo_dest, mac_to_path(mac)
        ))
        if not done_cb then return end

        local wanted = mac:lower()
        local deadline = os.time() + CONNECT_TIMEOUT
        local function poll()
            if BT.getConnectedSet()[wanted] then
                done_cb(true, BT.getConnectedName())
            elseif os.time() >= deadline then
                done_cb(false, "timeout")
            else
                UIManager:scheduleIn(CONNECT_POLL, poll)
            end
        end
        UIManager:scheduleIn(CONNECT_POLL, poll)
    end

    function BT.disconnect(mac, done_cb)
        if not mac or not probe_kobo_dbus() then
            if done_cb then done_cb(false, mac and "unavailable" or "no address") end
            return
        end
        os.execute(string.format(
            "dbus-send --system --print-reply --dest=%s %s org.bluez.Device1.Disconnect >/dev/null 2>&1 &",
            kobo_dest, mac_to_path(mac)
        ))
        if not done_cb then return end

        local wanted = mac:lower()
        local deadline = os.time() + STATE_TIMEOUT
        local function poll()
            if not BT.getConnectedSet()[wanted] then
                done_cb(true)
            elseif os.time() >= deadline then
                done_cb(false, "timeout")
            else
                UIManager:scheduleIn(STATE_POLL, poll)
            end
        end
        UIManager:scheduleIn(STATE_POLL, poll)
    end
end

return BT
