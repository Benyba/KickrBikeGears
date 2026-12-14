// KickrBikeGears 1.2.0: adaptive layout, production configuration.
// Protocol reference (zero-based positions in bytes 2 and 3):
// https://github.com/stareat/wahoo-kickr-bike-shift-display/blob/main/wahoo-kickr-bike-shift-display.ino
using Toybox.Application;
using Toybox.BluetoothLowEnergy as Ble;
using Toybox.Graphics as Gfx;
using Toybox.Lang;
using Toybox.System;
using Toybox.WatchUi;

module KickrConfig {
    const VERSION = "1.2.0";
    // true = synthetic gears, clearly labelled DEMO. false = real BLE only.
    const DEMO = false;
    const DEMO_FRONT_COUNT = 3;
    const DEMO_REAR_COUNT = 13;
    // Optional exact advertised name, e.g. "KICKR BIKE SHIFT 720C".
    // Empty = SHIFT name OR advertised Wahoo gearing service.
    // An explicit name remains a strict filter (no service fallback).
    const BIKE_NAME = "";
    // Enable only for troubleshooting. No diagnostic counters on the display.
    const DEBUG = false;
}

// Pure decoder: [displayFront, displayRear, frontCount, rearCount].
// A malformed/unknown packet must not leave an apparently valid old gear.
function decodeKickrGearPacket(data as Lang.ByteArray or Null) as Lang.Array<Lang.Number> or Null {
    if (data == null || data.size() < 6) { return null; }
    var front = data[2];
    var rear = data[3];
    var fronts = data[4];
    var rears = data[5];
    // Defensive prototype limits, NOT an official Wahoo specification.
    if (fronts < 1 || fronts > 4 || rears < 1 || rears > 32) {
        return null;
    }
    if (front >= fronts || rear >= rears) { return null; }
    return [front + 1, rear + 1, fronts, rears];
}

class KickrBikeGearsApp extends Application.AppBase {
    var _ble;
    var _view;

    function initialize() {
        AppBase.initialize();
        _ble = new KickrBle();
        _view = new KickrBikeGearsView(_ble);
    }

    function onStart(state) {
        if (!KickrConfig.DEMO) { _ble.start(); }
    }

    function getInitialView() { return [_view]; }

    function onStop(state) {
        if (!KickrConfig.DEMO) { _ble.stop(); }
    }
}

class KickrBle extends Ble.BleDelegate {
    var gears as Lang.Array<Lang.Number> or Null = null;
    var statusText = "Initializing";
    var _service;
    var _gearUuid;
    var _device = null;
    var _characteristic = null;
    var _state = "idle";
    var _since = 0;
    var _retryAt = 0;
    var _profileReady = false;
    var _active = false;
    var _scanPackets = 0;
    var _scanNamedPackets = 0;
    var _scanLogKeys as Lang.Dictionary = {};
    var _scanLogCount = 0;

    function initialize() {
        BleDelegate.initialize();
        _service = Ble.stringToUuid("a026ee0d-0a7d-4ab3-97fa-f1500f9feb8b");
        _gearUuid = Ble.stringToUuid("a026e03a-0a7d-4ab3-97fa-f1500f9feb8b");
    }

    function log(text) {
        if (KickrConfig.DEBUG) { System.println("KICKR: " + text); }
    }

    function isState(expected as Lang.String) as Lang.Boolean {
        // Monkey C ==/!= do not compare String contents.
        return _state.equals(expected);
    }

    function setState(state, text) {
        _state = state;
        _since = System.getTimer();
        statusText = text;
        log(text);
        WatchUi.requestUpdate();
    }

    function start() {
        _active = true;
        _profileReady = false;
        try {
            log("Version " + KickrConfig.VERSION + "; real BLE; exact name filter=" + KickrConfig.BIKE_NAME);
            Ble.setDelegate(self);
            setState("register", "Initializing");
            Ble.registerProfile({
                :uuid => _service,
                :characteristics => [{
                    :uuid => _gearUuid,
                    :descriptors => [Ble.cccdUuid()]
                }]
            });
        } catch (e) {
            log(e.toString());
            setState("fatal", "BLE profile error");
        }
    }

    function stop() {
        log("APP STOP");
        _active = false;
        _state = "stopped";
        gears = null;
        _characteristic = null;
        try { Ble.setScanState(Ble.SCAN_STATE_OFF); } catch (e) {}
        var old = _device;
        _device = null;
        if (old != null) {
            try { Ble.unpairDevice(old); } catch (e) {}
        }
    }

    function fail(text) {
        if (!_active) { return; }
        gears = null;
        _characteristic = null;
        log("RETRY reason=" + text);
        setState("retry", "Reconnecting...");
        _retryAt = System.getTimer() + 8000;
        try { Ble.setScanState(Ble.SCAN_STATE_OFF); } catch (e) {}
        var old = _device;
        _device = null;
        if (old != null) {
            try { Ble.unpairDevice(old); } catch (e) {}
        }
    }

    function scan() {
        if (!_active || !_profileReady) { return; }
        try {
            var available = Ble.getAvailableConnectionCount();
            log("SCAN REQUEST available=" + available.toString());
            if (available < 1) {
                fail("BLE busy");
                return;
            }
            _scanPackets = 0;
            _scanNamedPackets = 0;
            _scanLogKeys = {};
            _scanLogCount = 0;
            setState("scan", "Searching SHIFT");
            Ble.setScanState(Ble.SCAN_STATE_SCANNING);
        } catch (e) {
            log(e.toString());
            fail("BLE scan error");
        }
    }

    // Keep the working 0.8 compute/onUpdate watchdog paths, without counters.
    // State/time guards avoid duplicate transitions. No free-running timer.
    function tick() {
        if (!_active) { return; }
        var now = System.getTimer();
        if (isState("retry") && now >= _retryAt) {
            scan();
        } else if ((isState("scan") || isState("pair") ||
                    isState("subscribe")) && now - _since > 30000) {
            if (KickrConfig.DEBUG && isState("scan")) {
                log("SCAN SUMMARY packets=" + _scanPackets.toString() +
                    " named=" + _scanNamedPackets.toString());
            }
            fail("BLE timeout");
       } else if (isState("register") && now - _since > 15000) {
            // Some older Edge firmware (e.g. Edge 830) never calls
            // onProfileRegister. Try scanning anyway instead of giving up.
            log("PROFILE CALLBACK TIMEOUT: scanning anyway");
            _profileReady = true;
            scan();
        }
        // Do not expire a gear just because no shift occurred:
        // notifications are event-driven, not a heartbeat.
    }

    function onProfileRegister(uuid, result) {
        if (!_active || !uuid.equals(_service)) { return; }
        // Late callback after the timeout fallback: scanning already started.
        if (_profileReady) { return; }
        if (result != Ble.STATUS_SUCCESS) {
            setState("fatal", "Profile error " + result.toString());
            return;
        }
        _profileReady = true;
        scan();
    }

    function onScanStateChange(scanState, result) {
        log("SCAN STATE " + scanState.toString() + " status=" + result.toString());
        if (_active && isState("scan") && result != Ble.STATUS_SUCCESS) {
            fail("Scan error " + result.toString());
        }
    }

    // Bounded diagnostics: at most 24 distinct advertising payloads per scan.
    // Counts represent received packets, NOT the number of distinct devices.
    function logScan(scanResult as Ble.ScanResult, name as Lang.String or Null, services as Lang.String) {
        if (!KickrConfig.DEBUG || _scanLogCount >= 24) { return; }
        var rawText = "";
        var raw = scanResult.getRawData();
        if (raw != null) {
            for (var i = 0; i < raw.size() && i < 64; i += 1) {
                rawText += raw[i].format("%02X");
            }
        }
        var label = name == null ? "<no name>" : name;
        var key = label + "|" + services + "|" + rawText;
        if (_scanLogKeys.hasKey(key)) { return; }
        _scanLogKeys[key] = true;
        _scanLogCount += 1;
        log("SCAN name=" + label + " rssi=" + scanResult.getRssi().toString());
        log("SERVICES " + services);
        log("ADV " + rawText);
    }

    function onScanResults(results as Ble.Iterator) as Void {
        if (!_active || !isState("scan")) { return; }
        for (var item = results.next(); item != null; item = results.next()) {
            // Iterator.next() returns Object or Null, not ScanResult.
            // This callback's iterator contains ScanResult instances.
            var scanResult = item as Ble.ScanResult;
            var name = scanResult.getDeviceName();
            if (KickrConfig.DEBUG) {
                _scanPackets += 1;
                if (name != null) { _scanNamedPackets += 1; }
            }
            var hasGearService = false;
            var serviceText = "";
            var services = scanResult.getServiceUuids();
            if (services != null) {
                for (var entry = services.next(); entry != null; entry = services.next()) {
                    var uuid = entry as Ble.Uuid;
                    if (uuid.equals(_service)) { hasGearService = true; }
                    if (KickrConfig.DEBUG) { serviceText += uuid.toString() + " "; }
                }
            }
            if (KickrConfig.DEBUG) { logScan(scanResult, name, serviceText); }
            var matches = false;
            var reason = "";
            if (KickrConfig.BIKE_NAME.length() > 0) {
                matches = name != null && name.equals(KickrConfig.BIKE_NAME);
                reason = "exact name";
            } else {
                matches = name != null && name.find("KICKR BIKE SHIFT") == 0;
                reason = "SHIFT name";
                if (!matches && hasGearService) {
                    matches = true;
                    reason = "Wahoo gearing service";
                }
            }
            if (!matches) { continue; }
            log("MATCH via " + reason);
            setState("pair", "Connecting...");
            try {
                Ble.setScanState(Ble.SCAN_STATE_OFF);
                _device = Ble.pairDevice(scanResult);
                log(_device == null ? "PAIR returned null" : "PAIR accepted");
                if (_device == null) { fail("Connection failed"); }
            } catch (e) {
                log(e.toString());
                fail("Connection error");
            }
            return;
        }
    }

    function onConnectedStateChanged(device, state) {
        log("CONNECTION state=" + state.toString());
        if (!_active || _device == null || !device.equals(_device)) { return; }
        if (state != Ble.CONNECTION_STATE_CONNECTED) {
            fail("SHIFT disconnected");
            return;
        }
        gears = null;
        try {
            var service = device.getService(_service);
            if (service == null) { fail("Service missing"); return; }
            _characteristic = service.getCharacteristic(_gearUuid);
            if (_characteristic == null) { fail("Data missing"); return; }
            var cccd = _characteristic.getDescriptor(Ble.cccdUuid());
            if (cccd == null) { fail("CCCD missing"); return; }
            setState("subscribe", "Connecting...");
            // Only a notification subscription. No resistance/gear commands.
            cccd.requestWrite([0x01, 0x00]b);
        } catch (e) {
            log(e.toString());
            fail("Subscription error");
        }
    }

    function onDescriptorWrite(descriptor, result) {
        if (!_active || !isState("subscribe")) { return; }
        if (!descriptor.getCharacteristic().getUuid().equals(_gearUuid)) { return; }
        if (result != Ble.STATUS_SUCCESS) {
            fail("CCCD error " + result.toString());
            return;
        }
        // No forced read: the reference implementation uses notifications only.
        setState("ready", gears == null ? "Shift a gear" : "Connected");
    }

    function onCharacteristicChanged(characteristic as Ble.Characteristic, value as Lang.ByteArray) as Void {
        if (!_active || _device == null ||
            (!isState("subscribe") && !isState("ready")) ||
            !characteristic.getUuid().equals(_gearUuid)) { return; }
        if (KickrConfig.DEBUG) {
            var raw = "";
            for (var i = 0; i < value.size() && i < 20; i += 1) {
                raw += value[i].format("%02X") + " ";
            }
            log("RX " + raw);
        }
        gears = decodeKickrGearPacket(value);
        statusText = gears == null ? "Data unavailable" : "Connected";
        WatchUi.requestUpdate();
    }
}

class KickrBikeGearsView extends WatchUi.DataField {
    var _ble as KickrBle;
    var _demoTick = 0;
    var _demoGears as Lang.Array<Lang.Number> = [
        1, 1, KickrConfig.DEMO_FRONT_COUNT, KickrConfig.DEMO_REAR_COUNT
    ];

    function initialize(ble as KickrBle) {
        DataField.initialize();
        _ble = ble;
    }

    function compute(info) {
        if (KickrConfig.DEMO) {
            _demoTick += 1;
            _demoGears = [
                ((_demoTick / (2 * KickrConfig.DEMO_REAR_COUNT)).toNumber()
                    % KickrConfig.DEMO_FRONT_COUNT) + 1,
                ((_demoTick / 2).toNumber() % KickrConfig.DEMO_REAR_COUNT) + 1,
                KickrConfig.DEMO_FRONT_COUNT, KickrConfig.DEMO_REAR_COUNT
            ];
        } else {
            _ble.tick();
        }
    }

    function onLayout(dc) {
        // All drawing is relative to the actual field, not screen resolution.
    }

    function fittedText(dc, text, y, maxWidth, font) {
        var shown = text;
        while (shown.length() > 0 &&
               dc.getTextWidthInPixels(shown, font) > maxWidth) {
            shown = shown.substring(0, shown.length() - 1);
        }
        dc.drawText(dc.getWidth() / 2, y, font, shown, Gfx.TEXT_JUSTIFY_CENTER);
    }

    // Schematic sizes, not actual tooth counts. Selected position is 1-based.
    // Older Edge devices (API 3.x) allow at most 9 arguments per call.
    var _fg = Gfx.COLOR_BLACK;
    var _bg = Gfx.COLOR_WHITE;
    var _step = 0;

    function drawGearGroup(dc, x, y, width, height, count, selected, front) {
        // Shared step ensures identical front/rear bar widths.
        var step = _step;
        var fg = _fg;
        var bg = _bg;
        var barWidth = step - (step < 8 ? 2 : 3);
        if (barWidth < 2 || height < 8) { return; }
        var startX = x + ((width - count * step) / 2).toNumber();
        var minHeight = (height / 4).toNumber();
        if (minHeight < 6) { minHeight = 6; }
        for (var i = 0; i < count; i += 1) {
            var bh = height;
            if (count > 1) {
                if (front) {
                    // Chainrings: small to large, left to right.
                    bh = (height / 2 + height * i / (2 * (count - 1))).toNumber();
                } else {
                    // Cassette: large to small, left to right.
                    bh = height - ((height - minHeight) * i / (count - 1)).toNumber();
                }
            }
            var bx = startX + i * step + 1;
            var by = y + height - bh;
            if (i + 1 == selected) {
                dc.setColor(Gfx.COLOR_ORANGE, bg);
                dc.fillRectangle(bx, by, barWidth, bh);
            }
            dc.setColor(fg, bg);
            dc.drawRectangle(bx, by, barWidth, bh);
        }
    }

    // Use a fixed three-digit budget even for 1/1. Each font is measured
    // once, independently of the current gear, field position and BLE state.
    var _fonts as Lang.Array<Gfx.FontDefinition> = [
                  Gfx.FONT_NUMBER_THAI_HOT, Gfx.FONT_NUMBER_HOT,
                  Gfx.FONT_NUMBER_MEDIUM, Gfx.FONT_NUMBER_MILD,
                  Gfx.FONT_LARGE, Gfx.FONT_MEDIUM, Gfx.FONT_SMALL,
                  Gfx.FONT_TINY, Gfx.FONT_XTINY] as Lang.Array<Gfx.FontDefinition>;
    var _digitWidths as Lang.Array<Lang.Number> = [0, 0, 0, 0, 0, 0, 0, 0, 0] as Lang.Array<Lang.Number>;

    function digitWidth(dc, index as Lang.Number) as Lang.Number {
        if (_digitWidths[index] == 0) {
            var widest = 0;
            for (var d = 0; d < 10; d += 1) {
                var dw = dc.getTextWidthInPixels(d.toString(), _fonts[index]);
                if (dw > widest) { widest = dw; }
            }
            _digitWidths[index] = widest;
        }
        return _digitWidths[index];
    }

    function slashSpace(fh) {
        var space = (fh / 4).toNumber();
        return space < 4 ? 4 : space;
    }

    // Font names alone do not guarantee the same size order on every Edge.
    function gearFont(dc, maxW, maxH) as Lang.Number {
        var best = -1;
        var tallest = 0;
        for (var i = 0; i < _fonts.size(); i += 1) {
            var fh = dc.getFontHeight(_fonts[i]);
            if (fh <= tallest || fh > maxH) { continue; }
            var need = 3 * digitWidth(dc, i) + 2 * slashSpace(fh);
            if (need <= maxW) {
                best = i;
                tallest = fh;
            }
        }
        return best;
    }

    // Draw the separator ourselves: some number fonts lack the slash glyph.
    function drawRatio(dc, cx, top, index as Lang.Number, g as Lang.Array<Lang.Number>) {
        var font = _fonts[index];
        var fh = dc.getFontHeight(font);
        var a = g[0].toString();
        var b = g[1].toString();
        var wa = dc.getTextWidthInPixels(a, font);
        var wb = dc.getTextWidthInPixels(b, font);
        var space = slashSpace(fh);
        var mid = cx + ((wa - wb) / 2).toNumber();
        var cy = top + (fh / 2).toNumber();
        var dx = (space / 2).toNumber();
        var dy = (fh * 28 / 100).toNumber();
        var pen = (fh / 15).toNumber();
        if (pen < 1) { pen = 1; }
        dc.drawText(mid - space - wa, top, font, a, Gfx.TEXT_JUSTIFY_LEFT);
        dc.setPenWidth(pen);
        dc.drawLine(mid - dx, cy + dy, mid + dx, cy - dy);
        dc.setPenWidth(1);
        dc.drawText(mid + space, top, font, b, Gfx.TEXT_JUSTIFY_LEFT);
    }

    // Centre within the real box, but use a common font budget for rows
    // split by dividers. A five-row Edge page may end in a taller last row.
    function heightBudget(h) {
        if (h < 58) { return h; }
        if (h < 62) { return 58; }
        if (h < 74) { return 62; }
        if (h < 88) { return 74; }
        if (h < 96) { return 88; }
        if (h < 114) { return 96; }
        if (h < 126) { return 114; }
        if (h < 138) { return 126; }
        return ((h + 4) / 10).toNumber() * 10 - 4;
    }

    function drawPair(dc, cx, top, width, height, title, g as Lang.Array<Lang.Number>, index as Lang.Number) {
        var small = Gfx.FONT_XTINY;
        var sh = dc.getFontHeight(small);
        var fh = dc.getFontHeight(_fonts[index]);
        var y = top + ((height - sh - fh) / 2).toNumber();
        if (dc.getTextWidthInPixels(title, small) > width) {
            title = KickrConfig.DEMO ? "DEMO" : "KICKR";
        }
        dc.drawText(cx, y, small, title, Gfx.TEXT_JUSTIFY_CENTER);
        drawRatio(dc, cx, y + sh, index, g);
    }

    // Reserve identical bar widths for both groups before choosing a layout.
    function barStep(width, g as Lang.Array<Lang.Number>) {
        var usable = width - 10;
        var frontWidth = (usable / 4).toNumber();
        var a = (frontWidth / g[2]).toNumber();
        var b = ((usable - frontWidth) / g[3]).toNumber();
        return a < b ? a : b;
    }

    function drawGraph(dc, x, y, width, height, g as Lang.Array<Lang.Number>, labels) {
        var frontWidth = ((width - 10) / 4).toNumber();
        var rearWidth = width - 10 - frontWidth;
        var rearX = x + frontWidth + 10;
        var small = Gfx.FONT_XTINY;
        _step = barStep(width, g);
        if (labels) {
            var left = "FRONT";
            var right = "REAR";
            if (dc.getTextWidthInPixels(left, small) > frontWidth - 2) { left = "F"; }
            if (dc.getTextWidthInPixels(right, small) > rearWidth - 2) { right = "R"; }
            dc.drawText(x + frontWidth / 2, y, small, left, Gfx.TEXT_JUSTIFY_CENTER);
            dc.drawText(rearX + rearWidth / 2, y, small, right, Gfx.TEXT_JUSTIFY_CENTER);
            var offset = dc.getFontHeight(small) + 2;
            y += offset;
            height -= offset;
        }
        dc.drawLine(rearX - 5, y, rearX - 5, y + height - 1);
        drawGearGroup(dc, x, y, frontWidth, height, g[2], g[0], true);
        drawGearGroup(dc, rearX, y, rearWidth, height, g[3], g[1], false);
    }

    // A very shallow full-width strip has no room to stack a heading
    // above the value. Place the title, ratio and gears on a single line.
    function strip(dc, w, h, bw, bh, title, g as Lang.Array<Lang.Number>) {
        if (bw < 364 || bh > 74 || bh < 42) { return false; }
        var small = Gfx.FONT_XTINY;
        var tw = dc.getTextWidthInPixels(title, small);
        var labelW = dc.getTextWidthInPixels("DEMO - KICKR", small);
        var realW = dc.getTextWidthInPixels("KICKR SHIFT", small);
        if (realW > labelW) { labelW = realW; }
        var col = (bw / 4).toNumber();
        var graphW = bw - labelW - col - 22;
        var index = gearFont(dc, col - 2, bh - 4);
        if (index < 0 || barStep(graphW, g) < 5 || tw > labelW) { return false; }
        var pad = ((w - bw) / 2).toNumber() + 4;
        var y = ((h - dc.getFontHeight(small)) / 2).toNumber();
        dc.drawText(pad + labelW / 2, y, small, title, Gfx.TEXT_JUSTIFY_CENTER);
        var top = ((h - dc.getFontHeight(_fonts[index])) / 2).toNumber();
        drawRatio(dc, pad + labelW + 7 + col / 2, top, index, g);
        drawGraph(dc, pad + labelW + col + 14, 6, graphW, h - 12, g, false);
        return true;
    }

    // Short, wide rows: put the current ratio beside the graph rather
    // than squeezing the graph between three lines of text.
    function wideRow(dc, w, h, bw, bh, title, g as Lang.Array<Lang.Number>) {
        if (bh < 58 || bw < 196 || bw * 10 < bh * 27) { return false; }
        var col = (bw * 2 / 5).toNumber();
        var graphW = bw - col - 10;
        if (barStep(graphW, g) < 5) { return false; }
        var sh = dc.getFontHeight(Gfx.FONT_XTINY);
        var cap = bh - sh - 2;
        // Match the same row in a half-width slot, even when a taller
        // number font would fit the full-width slot on its own.
        if (cap > 64 && bh <= 166) { cap = 64; }
        var index = gearFont(dc, col - 4, cap);
        if (index < 0) { return false; }
        var pad = ((w - bw) / 2).toNumber();
        drawPair(dc, pad + col / 2, 0, col - 4, h, title, g, index);
        var margin = (h / 10).toNumber();
        var limit = (graphW * 44 / 100).toNumber();
        if (h - 2 * margin > limit) { margin = ((h - limit) / 2).toNumber(); }
        drawGraph(dc, pad + col + 6, margin, graphW, h - 2 * margin, g, false);
        return true;
    }

    function stacked(dc, w, h, bw, bh, title, g as Lang.Array<Lang.Number>) {
        var small = Gfx.FONT_XTINY;
        var sh = dc.getFontHeight(small);
        var graphW = bw - 10;
        if (barStep(graphW, g) < 5) { return false; }
        // Grow the bar area gradually, without shrinking the ratio when
        // the next taller layout becomes available.
        var minGraph = ((bh - 64) / 2).toNumber();
        if (minGraph > bh * 3 / 10) { minGraph = (bh * 3 / 10).toNumber(); }
        if (minGraph < 24) { minGraph = 24; }
        if (bh == 114) { minGraph = 24; }
        var cap = (bh * 2 / 5).toNumber();
        if (cap < 64) { cap = 64; }
        if (cap > sh * 5) { cap = sh * 5; }
        var room = bh - sh - minGraph - 6;
        if (cap > room) { cap = room; }
        var index = gearFont(dc, bw - 8, cap);
        if (index < 0) { return false; }
        var header = sh + dc.getFontHeight(_fonts[index]);
        var y = header + 2;
        var graphH = h - y - 4;
        var spare = bh - header - 6 - minGraph;
        drawPair(dc, w / 2, 1, bw - 8, header, title, g, index);

        // Secondary text never displaces a usable graph. Budget the footer
        // independently of whether the current rear position has two digits.
        if (spare >= sh + 4 &&
            dc.getTextWidthInPixels("Front /  Rear /", small) +
                6 * digitWidth(dc, 8) <= bw - 8) {
            var detail = "Front " + g[0].toString() + "/" + g[2].toString() +
                         "  Rear " + g[1].toString() + "/" + g[3].toString();
            dc.drawText(w / 2, h - sh - 2, small, detail, Gfx.TEXT_JUSTIFY_CENTER);
            graphH -= sh + 3;
            spare -= sh + 3;
        }
        drawGraph(dc, (w - graphW) / 2, y, graphW, graphH, g,
                  bw >= 180 && spare >= sh + 6);
        return true;
    }

    function onUpdate(dc) {
        if (!KickrConfig.DEMO) { _ble.tick(); }
        var w = dc.getWidth();
        var h = dc.getHeight();
        _bg = getBackgroundColor();
        _fg = _bg == Gfx.COLOR_BLACK ? Gfx.COLOR_WHITE : Gfx.COLOR_BLACK;
        dc.setColor(_fg, _bg);
        dc.clear();
        var g = KickrConfig.DEMO ? _demoGears : _ble.gears;
        var title = KickrConfig.DEMO ? "DEMO - KICKR" : "KICKR SHIFT";
        var small = Gfx.FONT_XTINY;
        var sh = dc.getFontHeight(small);
        if (g == null) {
            var line = (h - sh) / 2;
            if (h >= 2 * sh + 2) {
                fittedText(dc, title, 1, w - 6, small);
                line = sh + (h - 2 * sh) / 2;
            }
            if (h >= 3 * sh + dc.getFontHeight(Gfx.FONT_MEDIUM) + 8) {
                fittedText(dc, "-- / --", sh + 3, w - 8, Gfx.FONT_MEDIUM);
                line = h - sh - 2;
            }
            fittedText(dc, _ble.statusText, line, w - 6, small);
            return;
        }

        var bw = ((w + 4) / 8).toNumber() * 8 - 4;
        var bh = heightBudget(h);
        if (strip(dc, w, h, bw, bh, title, g)) { return; }
        if (wideRow(dc, w, h, bw, bh, title, g)) { return; }
        if (bh >= 74 && stacked(dc, w, h, bw, bh, title, g)) { return; }
        // Smallest slots: keep the largest stable ratio and no micro-bars.
        var index = gearFont(dc, bw - 4, bh - sh);
        if (index >= 0) {
            drawPair(dc, w / 2, 0, bw - 4, h, title, g, index);
        } else {
            var value = g[0].toString() + "/" + g[1].toString();
            if (KickrConfig.DEMO) { value = "DEMO " + value; }
            fittedText(dc, value, (h - sh) / 2, w - 2, small);
        }
    }
}
