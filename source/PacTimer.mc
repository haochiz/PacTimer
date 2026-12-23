import Toybox.Application;
import Toybox.Application.Storage;
import Toybox.Attention;
import Toybox.Background;
import Toybox.Complications;
import Toybox.Graphics;
import Toybox.Lang;
import Toybox.System;
import Toybox.Time;
import Toybox.Time.Gregorian;
import Toybox.Timer;
import Toybox.WatchUi;

// Shared stopwatch and independent reminder state accessible from app, glance, and background service
(:background, :glance)
module PacTimerStore {
    const KEY_RUNNING = "swRunning";
    const KEY_PAUSED = "swPaused";
    const KEY_PAUSED_ELAPSED = "swPausedElapsed";
    const KEY_CUR_LAP_PAUSED = "swCurLapPaused";
    const KEY_LAST_RESUME = "swLastResume";
    const KEY_LAP_STARTS = "swLapStarts";
    const KEY_LAP_ENDS = "swLapEnds";
    const KEY_LAP_DURS = "swLapDurs";

    const KEY_REMINDER_MIN = "remIntervalMin";
    const KEY_REMINDER_NEXT = "remNextEpoch";
    const KEY_LAST_FG_REM = "remLastFg";

    const MAX_LAPS = 4;

    function isRunning() as Boolean {
        var val = Storage.getValue(KEY_RUNNING);
        return (val instanceof Boolean) ? val : false;
    }

    function isPaused() as Boolean {
        if (isRunning()) {
            return false;
        }
        var val = Storage.getValue(KEY_PAUSED);
        return (val instanceof Boolean) ? val : false;
    }

    function getNumberKey(key as String) as Number {
        var val = Storage.getValue(key);
        return (val instanceof Number) ? val : 0;
    }

    function getNumberArrayKey(key as String) as Array<Number> {
        var out = [] as Array<Number>;
        var val = Storage.getValue(key);
        if (val instanceof Array) {
            for (var i = 0; i < val.size(); i++) {
                var item = val[i];
                if (item instanceof Number) {
                    out.add(item);
                }
            }
        }
        return out;
    }

    function getLapStarts() as Array<Number> {
        return getNumberArrayKey(KEY_LAP_STARTS);
    }

    function getLapEnds() as Array<Number> {
        return getNumberArrayKey(KEY_LAP_ENDS);
    }

    function getLapDurs() as Array<Number> {
        return getNumberArrayKey(KEY_LAP_DURS);
    }

    function getLapCount() as Number {
        return getLapStarts().size();
    }

    // Total active elapsed seconds across all laps (live if running, frozen if paused, 0 if idle)
    function getTotalElapsedSec() as Number {
        var base = getNumberKey(KEY_PAUSED_ELAPSED);
        if (isRunning()) {
            var delta = Time.now().value() - getNumberKey(KEY_LAST_RESUME);
            return base + ((delta > 0) ? delta : 0);
        }
        return isPaused() ? base : 0;
    }

    // Active elapsed seconds for the current open lap
    function getCurrentLapElapsedSec() as Number {
        var base = getNumberKey(KEY_CUR_LAP_PAUSED);
        if (isRunning()) {
            var delta = Time.now().value() - getNumberKey(KEY_LAST_RESUME);
            return base + ((delta > 0) ? delta : 0);
        }
        return isPaused() ? base : 0;
    }

    // Independent clock-aligned reminder interval in minutes (0 = OFF, 15, 30, or 60)
    function getReminderMin() as Number {
        var val = Storage.getValue(KEY_REMINDER_MIN);
        if (val instanceof Number && (val == 0 || val == 15 || val == 30 || val == 60)) {
            return val;
        }
        return 0;
    }

    // Compute the next exact clock-aligned boundary (:00/:15/:30/:45, :00/:30, or :00) in local time
    function nextAlignedEpoch(nowEpoch as Number, intervalMin as Number) as Number {
        var info = Gregorian.info(new Time.Moment(nowEpoch), Time.FORMAT_SHORT);
        var secInHour = info.min * 60 + info.sec;
        var stepSec = intervalMin * 60;
        var rem = stepSec - (secInHour % stepSec);
        if (rem < 5) {
            rem += stepSec;
        }
        return nowEpoch + rem;
    }

    // Register or cancel the independent background reminder at the next clock-aligned boundary
    function scheduleReminder(nowEpoch as Number, intervalMin as Number) as Void {
        if (intervalMin <= 0) {
            Storage.setValue(KEY_REMINDER_NEXT, 0);
            try {
                Background.deleteTemporalEvent();
            } catch (ex) {
            }
            return;
        }

        var target = nextAlignedEpoch(nowEpoch, intervalMin);
        Storage.setValue(KEY_REMINDER_NEXT, target);
        try {
            Background.registerForTemporalEvent(new Time.Moment(target));
        } catch (ex) {
            // If Garmin rejects a window under 5 minutes, advance to the following aligned slot
            var fallback = target + intervalMin * 60;
            Storage.setValue(KEY_REMINDER_NEXT, fallback);
            try {
                Background.registerForTemporalEvent(new Time.Moment(fallback));
            } catch (ex2) {
            }
        }
    }

    // Publish "R:<lap0Epoch>:<m0>,<m1>,..." (or "P:..." when paused, "" when idle) to PacMan watch face
    function publishComplication() as Void {
        try {
            var running = isRunning();
            var paused = isPaused();
            var starts = getLapStarts();
            if ((!running && !paused) || starts.size() == 0) {
                Complications.updateComplication(0, { :value => "" });
                return;
            }

            var minsStr = "";
            for (var i = 0; i < starts.size() && i < MAX_LAPS; i++) {
                var info = Gregorian.info(new Time.Moment(starts[i]), Time.FORMAT_SHORT);
                if (i > 0) {
                    minsStr += ",";
                }
                minsStr += info.min.toString();
            }
            var prefix = running ? "R:" : "P:";
            var payload = prefix + starts[0].toString() + ":" + minsStr;
            Complications.updateComplication(0, { :value => payload });
        } catch (ex) {
        }
    }

    // Format elapsed seconds as MM:SS under 1 hour, or H:MM:SS at 1 hour and above
    function formatElapsed(totalSec as Number) as String {
        if (totalSec < 0) {
            totalSec = 0;
        }
        var h = totalSec / 3600;
        var m = (totalSec % 3600) / 60;
        var s = totalSec % 60;
        if (h > 0) {
            return h.toString() + ":" + m.format("%02d") + ":" + s.format("%02d");
        }
        return m.format("%02d") + ":" + s.format("%02d");
    }

    // Format a Unix epoch as 24-hour HH:MM for lap calendar logging and wake prompts
    function formatClockHM(epoch as Number) as String {
        var info = Gregorian.info(new Time.Moment(epoch), Time.FORMAT_SHORT);
        return info.hour.format("%02d") + ":" + info.min.format("%02d");
    }

    // Compact rounded duration for lap list (e.g. "<1m", "25m", "1h", "1h 15m")
    function formatShortDuration(totalSec as Number) as String {
        if (totalSec < 60) {
            return "<1m";
        }
        var mins = (totalSec + 30) / 60;
        if (mins < 60) {
            return mins.toString() + "m";
        }
        var h = mins / 60;
        var m = mins % 60;
        if (m == 0) {
            return h.toString() + "h";
        }
        return h.toString() + "h " + m.toString() + "m";
    }
}

(:background)
class PacTimerApp extends Application.AppBase {
    function initialize() { AppBase.initialize(); }

    function getInitialView() {
        return [new PacTimerView(), new PacTimerDelegate()];
    }

    (:glance)
    function getGlanceView() {
        return [new PacTimerGlanceView()];
    }

    function getServiceDelegate() {
        return [new PacTimerServiceDelegate()];
    }
}

// Independent clock-aligned reminder background service (runs regardless of stopwatch state)
(:background)
class PacTimerServiceDelegate extends System.ServiceDelegate {
    function initialize() { ServiceDelegate.initialize(); }

    function onTemporalEvent() as Void {
        var remMin = PacTimerStore.getReminderMin();
        if (remMin <= 0) {
            Background.exit(null);
            return;
        }

        var nowEpoch = Time.now().value();
        // Skip duplicate wake if the foreground view already buzzed for this boundary
        var lastFg = Storage.getValue(PacTimerStore.KEY_LAST_FG_REM);
        if (lastFg instanceof Number && (nowEpoch - lastFg) < 15) {
            Background.exit(null);
            return;
        }

        PacTimerStore.scheduleReminder(nowEpoch, remMin);
        // Round to nearest minute so a 1-2s early OS wake still displays the aligned boundary (e.g. 14:15)
        Background.requestApplicationWake(PacTimerStore.formatClockHM(nowEpoch + 30) + " - Check in?");
        Background.exit(null);
    }
}

// Glance view: 1 button press from the watch face
(:glance)
class PacTimerGlanceView extends WatchUi.GlanceView {
    var tickTimer as Timer.Timer?;

    function initialize() { GlanceView.initialize(); }

    function onShow() {
        tickTimer = new Timer.Timer();
        tickTimer.start(method(:onTick), 1000, true);
    }

    function onHide() {
        if (tickTimer != null) {
            tickTimer.stop();
            tickTimer = null;
        }
    }

    function onTick() as Void {
        WatchUi.requestUpdate();
    }

    function onUpdate(dc) {
        dc.setColor(Graphics.COLOR_BLACK, Graphics.COLOR_BLACK);
        dc.clear();

        var h = dc.getHeight();
        var running = PacTimerStore.isRunning();
        var paused = PacTimerStore.isPaused();
        var lapCount = PacTimerStore.getLapCount();
        var remMin = PacTimerStore.getReminderMin();

        var header = "PAC TIMER" + ((remMin > 0) ? ("  :" + remMin.toString()) : "");
        dc.setColor(Graphics.COLOR_YELLOW, Graphics.COLOR_TRANSPARENT);
        dc.drawText(0, h / 2 - 22, Graphics.FONT_XTINY, header, Graphics.TEXT_JUSTIFY_LEFT);

        if (running) {
            var elapsed = PacTimerStore.formatElapsed(PacTimerStore.getTotalElapsedSec());
            var suffix = (lapCount > 1) ? ("  L" + lapCount.toString() + "/4") : "";
            dc.setColor(Graphics.COLOR_GREEN, Graphics.COLOR_TRANSPARENT);
            dc.drawText(0, h / 2 + 2, Graphics.FONT_SMALL, elapsed + suffix, Graphics.TEXT_JUSTIFY_LEFT);
        } else if (paused) {
            var elapsed = PacTimerStore.formatElapsed(PacTimerStore.getTotalElapsedSec());
            dc.setColor(Graphics.COLOR_ORANGE, Graphics.COLOR_TRANSPARENT);
            dc.drawText(0, h / 2 + 2, Graphics.FONT_SMALL, "PAUSED  " + elapsed, Graphics.TEXT_JUSTIFY_LEFT);
        } else {
            dc.setColor(Graphics.COLOR_LT_GRAY, Graphics.COLOR_TRANSPARENT);
            dc.drawText(0, h / 2 + 2, Graphics.FONT_SMALL, "00:00", Graphics.TEXT_JUSTIFY_LEFT);
        }
    }
}

// Main full-screen stopwatch view with Garmin-style bezel icons
class PacTimerView extends WatchUi.View {
    var tickTimer as Timer.Timer?;

    function initialize() { View.initialize(); }

    function onShow() {
        tickTimer = new Timer.Timer();
        tickTimer.start(method(:onTick), 1000, true);
    }

    function onHide() {
        if (tickTimer != null) {
            tickTimer.stop();
            tickTimer = null;
        }
    }

    function onTick() as Void {
        // Trigger independent clock-aligned reminder directly if the app is open on screen
        var remMin = PacTimerStore.getReminderMin();
        if (remMin > 0) {
            var nowEpoch = Time.now().value();
            var nextRem = PacTimerStore.getNumberKey(PacTimerStore.KEY_REMINDER_NEXT);
            if (nextRem > 0 && nowEpoch >= nextRem) {
                var overdue = nowEpoch - nextRem;
                PacTimerStore.scheduleReminder(nowEpoch, remMin);
                // Only buzz if we hit the boundary live (not if nextRem went stale while closed)
                if (overdue <= 60) {
                    Storage.setValue(PacTimerStore.KEY_LAST_FG_REM, nowEpoch);
                    if (Attention has :vibrate) {
                        Attention.vibrate([new Attention.VibeProfile(75, 400)]);
                    }
                    if (Attention has :playTone) {
                        Attention.playTone(Attention.TONE_ALERT_HI);
                    }
                }
            }
        }
        WatchUi.requestUpdate();
    }

    function onUpdate(dc) {
        dc.setColor(Graphics.COLOR_BLACK, Graphics.COLOR_BLACK);
        dc.clear();

        var cx = dc.getWidth() / 2;
        var cy = dc.getHeight() / 2;
        var r = cx;
        var running = PacTimerStore.isRunning();
        var paused = PacTimerStore.isPaused();
        var lapCount = PacTimerStore.getLapCount();

        // Compact header so the main time and all 4 laps fit cleanly on screen
        if (running || paused) {
            dc.setColor(Graphics.COLOR_YELLOW, Graphics.COLOR_TRANSPARENT);
            dc.drawText(cx, 20, Graphics.FONT_XTINY, "LAP " + lapCount.toString() + " / " + PacTimerStore.MAX_LAPS.toString(), Graphics.TEXT_JUSTIFY_CENTER);
        } else {
            dc.setColor(Graphics.COLOR_YELLOW, Graphics.COLOR_TRANSPARENT);
            dc.drawText(cx, 26, Graphics.FONT_SMALL, "PAC TIMER", Graphics.TEXT_JUSTIFY_CENTER);
        }

        // Main center readout: current lap time (plus total time below once 2+ laps exist)
        if (running) {
            var curLap = PacTimerStore.formatElapsed(PacTimerStore.getCurrentLapElapsedSec());
            dc.setColor(Graphics.COLOR_GREEN, Graphics.COLOR_TRANSPARENT);
            dc.drawText(cx, 44, Graphics.FONT_NUMBER_MEDIUM, curLap, Graphics.TEXT_JUSTIFY_CENTER);

            if (lapCount > 1) {
                var tot = PacTimerStore.formatElapsed(PacTimerStore.getTotalElapsedSec());
                dc.setColor(Graphics.COLOR_LT_GRAY, Graphics.COLOR_TRANSPARENT);
                dc.drawText(cx, 100, Graphics.FONT_XTINY, "TOTAL " + tot, Graphics.TEXT_JUSTIFY_CENTER);
            }
        } else if (paused) {
            var curLap = PacTimerStore.formatElapsed(PacTimerStore.getCurrentLapElapsedSec());
            dc.setColor(Graphics.COLOR_ORANGE, Graphics.COLOR_TRANSPARENT);
            dc.drawText(cx, 44, Graphics.FONT_NUMBER_MEDIUM, curLap, Graphics.TEXT_JUSTIFY_CENTER);

            var sub = (lapCount > 1)
                ? ("PAUSED  " + PacTimerStore.formatElapsed(PacTimerStore.getTotalElapsedSec()))
                : "PAUSED";
            dc.setColor(Graphics.COLOR_ORANGE, Graphics.COLOR_TRANSPARENT);
            dc.drawText(cx, 100, Graphics.FONT_XTINY, sub, Graphics.TEXT_JUSTIFY_CENTER);
        } else {
            dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_TRANSPARENT);
            dc.drawText(cx, cy - 26, Graphics.FONT_NUMBER_MEDIUM, "00:00", Graphics.TEXT_JUSTIFY_CENTER);
        }

        // Show all recorded laps directly under the main time with fruit-colored dots
        if (lapCount > 0) {
            var starts = PacTimerStore.getLapStarts();
            var ends = PacTimerStore.getLapEnds();
            var durs = PacTimerStore.getLapDurs();
            var badgeColors = [Graphics.COLOR_RED, Graphics.COLOR_PINK, Graphics.COLOR_ORANGE, Graphics.COLOR_GREEN];
            var startY = 128;
            var rowH = 22;

            for (var i = 0; i < starts.size() && i < PacTimerStore.MAX_LAPS; i++) {
                var y = startY + i * rowH;
                var isOpen = (i == starts.size() - 1) && (i >= ends.size() || ends[i] == 0);
                var startHM = PacTimerStore.formatClockHM(starts[i]);
                var endHM = isOpen ? "NOW" : PacTimerStore.formatClockHM(ends[i]);
                var durSec = isOpen
                    ? PacTimerStore.getCurrentLapElapsedSec()
                    : ((i < durs.size()) ? durs[i] : 0);
                var line = startHM + "-" + endHM + " " + PacTimerStore.formatShortDuration(durSec);
                var tw = dc.getTextWidthInPixels(line, Graphics.FONT_XTINY);
                var textX = cx - tw / 2 + 5;

                dc.setColor(badgeColors[i], Graphics.COLOR_TRANSPARENT);
                dc.fillCircle(textX - 9, y + 10, 3);

                var textColor = isOpen
                    ? (running ? Graphics.COLOR_GREEN : Graphics.COLOR_ORANGE)
                    : Graphics.COLOR_WHITE;
                dc.setColor(textColor, Graphics.COLOR_TRANSPARENT);
                dc.drawText(textX, y, Graphics.FONT_XTINY, line, Graphics.TEXT_JUSTIFY_LEFT);
            }
        }

        // START button icon (2 o'clock): orange Pause when running, green Play when idle/paused
        var sx = cx + 90;
        var sy = cy - 52;
        if (running) {
            drawBezelArc(dc, cx, cy, r, 18, 42, Graphics.COLOR_ORANGE);
            dc.setColor(Graphics.COLOR_ORANGE, Graphics.COLOR_TRANSPARENT);
            dc.fillRectangle(sx - 6, sy - 7, 4, 14);
            dc.fillRectangle(sx + 2, sy - 7, 4, 14);
        } else {
            drawBezelArc(dc, cx, cy, r, 18, 42, Graphics.COLOR_GREEN);
            dc.setColor(Graphics.COLOR_GREEN, Graphics.COLOR_TRANSPARENT);
            dc.fillPolygon([[sx - 6, sy - 8], [sx - 6, sy + 8], [sx + 8, sy]]);
        }

        // DOWN button icon (8 o'clock): cyan Lap flag while running (< MAX_LAPS), or red Reset arrow when paused
        var dx = cx - 90;
        var dy = cy + 52;
        if (running && lapCount < PacTimerStore.MAX_LAPS) {
            drawBezelArc(dc, cx, cy, r, 198, 222, Graphics.COLOR_BLUE);
            dc.setColor(Graphics.COLOR_BLUE, Graphics.COLOR_TRANSPARENT);
            dc.fillRectangle(dx - 5, dy - 8, 2, 16);
            dc.fillPolygon([[dx - 3, dy - 8], [dx + 7, dy - 4], [dx - 3, dy + 1]]);
        } else if (paused) {
            drawBezelArc(dc, cx, cy, r, 198, 222, Graphics.COLOR_RED);
            dc.setColor(Graphics.COLOR_RED, Graphics.COLOR_TRANSPARENT);
            dc.setPenWidth(2);
            dc.drawArc(dx, dy, 8, Graphics.ARC_CLOCKWISE, 90, 180);
            dc.setPenWidth(1);
            dc.fillPolygon([[dx - 5, dy - 8], [dx + 1, dy - 12], [dx + 1, dy - 4]]);
        }

        // UP button icon (9 o'clock): menu icon to open ping reminder settings
        var ux = 22;
        var uy = cy;
        dc.setColor(Graphics.COLOR_LT_GRAY, Graphics.COLOR_TRANSPARENT);
        dc.fillRectangle(ux - 6, uy - 6, 12, 2);
        dc.fillRectangle(ux - 6, uy - 1, 12, 2);
        dc.fillRectangle(ux - 6, uy + 4, 12, 2);
    }

    function drawBezelArc(dc, cx as Number, cy as Number, r as Number, startDeg as Number, endDeg as Number, color as Number) as Void {
        dc.setColor(color, Graphics.COLOR_TRANSPARENT);
        dc.setPenWidth(4);
        dc.drawArc(cx, cy, r - 3, Graphics.ARC_COUNTER_CLOCKWISE, startDeg, endDeg);
        dc.setPenWidth(1);
    }
}

// Independent clock-aligned reminder settings screen (opened via UP or hold-UP)
class PacTimerReminderView extends WatchUi.View {
    var selectedIdx as Number;

    function initialize(initialIdx as Number) {
        View.initialize();
        selectedIdx = initialIdx;
    }

    function onUpdate(dc) {
        dc.setColor(Graphics.COLOR_BLACK, Graphics.COLOR_BLACK);
        dc.clear();

        var cx = dc.getWidth() / 2;
        var cy = dc.getHeight() / 2;
        var r = cx;

        dc.setColor(Graphics.COLOR_YELLOW, Graphics.COLOR_TRANSPARENT);
        dc.drawText(cx, 28, Graphics.FONT_SMALL, "REMINDER", Graphics.TEXT_JUSTIFY_CENTER);

        var labels = ["OFF", "15m  (:00/:15)", "30m  (:00/:30)", "60m  (:00)"];
        var startY = 72;
        var rowH = 34;

        for (var i = 0; i < labels.size(); i++) {
            var y = startY + i * rowH;
            if (i == selectedIdx) {
                dc.setColor(Graphics.COLOR_BLUE, Graphics.COLOR_TRANSPARENT);
                dc.fillRoundedRectangle(36, y - 2, dc.getWidth() - 72, 28, 6);
                dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_TRANSPARENT);
            } else {
                dc.setColor(Graphics.COLOR_LT_GRAY, Graphics.COLOR_TRANSPARENT);
            }
            dc.drawText(cx, y, Graphics.FONT_XTINY, labels[i], Graphics.TEXT_JUSTIFY_CENTER);
        }

        // Green START accent arc to confirm selection
        dc.setColor(Graphics.COLOR_GREEN, Graphics.COLOR_TRANSPARENT);
        dc.setPenWidth(4);
        dc.drawArc(cx, cy, r - 3, Graphics.ARC_COUNTER_CLOCKWISE, 18, 42);
        dc.setPenWidth(1);
    }
}

class PacTimerReminderDelegate extends WatchUi.BehaviorDelegate {
    var view as PacTimerReminderView;
    var options as Array<Number> = [0, 15, 30, 60];

    function initialize(v as PacTimerReminderView) {
        BehaviorDelegate.initialize();
        view = v;
    }

    function onPreviousPage() {
        view.selectedIdx = (view.selectedIdx + options.size() - 1) % options.size();
        WatchUi.requestUpdate();
        return true;
    }

    function onNextPage() {
        view.selectedIdx = (view.selectedIdx + 1) % options.size();
        WatchUi.requestUpdate();
        return true;
    }

    function onSelect() {
        var chosenMin = options[view.selectedIdx];
        Storage.setValue(PacTimerStore.KEY_REMINDER_MIN, chosenMin);
        PacTimerStore.scheduleReminder(Time.now().value(), chosenMin);
        WatchUi.popView(WatchUi.SLIDE_IMMEDIATE);
        return true;
    }

    function onTap(clickEvent) {
        return onSelect();
    }

    function onBack() {
        WatchUi.popView(WatchUi.SLIDE_IMMEDIATE);
        return true;
    }
}

class PacTimerDelegate extends WatchUi.BehaviorDelegate {
    function initialize() { BehaviorDelegate.initialize(); }

    function startStopwatch() as Void {
        var nowEpoch = Time.now().value();
        Storage.setValue(PacTimerStore.KEY_RUNNING, true);
        Storage.setValue(PacTimerStore.KEY_PAUSED, false);
        Storage.setValue(PacTimerStore.KEY_PAUSED_ELAPSED, 0);
        Storage.setValue(PacTimerStore.KEY_CUR_LAP_PAUSED, 0);
        Storage.setValue(PacTimerStore.KEY_LAST_RESUME, nowEpoch);
        Storage.setValue(PacTimerStore.KEY_LAP_STARTS, [nowEpoch]);
        Storage.setValue(PacTimerStore.KEY_LAP_ENDS, [0]);
        Storage.setValue(PacTimerStore.KEY_LAP_DURS, [0]);
        PacTimerStore.publishComplication();
        WatchUi.requestUpdate();
    }

    function pauseStopwatch() as Void {
        var nowEpoch = Time.now().value();
        var delta = nowEpoch - PacTimerStore.getNumberKey(PacTimerStore.KEY_LAST_RESUME);
        if (delta < 0) {
            delta = 0;
        }
        var totalElapsed = PacTimerStore.getNumberKey(PacTimerStore.KEY_PAUSED_ELAPSED) + delta;
        var curLapElapsed = PacTimerStore.getNumberKey(PacTimerStore.KEY_CUR_LAP_PAUSED) + delta;

        Storage.setValue(PacTimerStore.KEY_RUNNING, false);
        Storage.setValue(PacTimerStore.KEY_PAUSED, true);
        Storage.setValue(PacTimerStore.KEY_PAUSED_ELAPSED, totalElapsed);
        Storage.setValue(PacTimerStore.KEY_CUR_LAP_PAUSED, curLapElapsed);
        PacTimerStore.publishComplication();
        WatchUi.requestUpdate();
    }

    function resumeStopwatch() as Void {
        var nowEpoch = Time.now().value();
        Storage.setValue(PacTimerStore.KEY_RUNNING, true);
        Storage.setValue(PacTimerStore.KEY_PAUSED, false);
        Storage.setValue(PacTimerStore.KEY_LAST_RESUME, nowEpoch);
        PacTimerStore.publishComplication();
        WatchUi.requestUpdate();
    }

    function recordLap() as Void {
        var starts = PacTimerStore.getLapStarts();
        if (starts.size() == 0 || starts.size() >= PacTimerStore.MAX_LAPS) {
            return;
        }

        var nowEpoch = Time.now().value();
        var delta = nowEpoch - PacTimerStore.getNumberKey(PacTimerStore.KEY_LAST_RESUME);
        if (delta < 0) {
            delta = 0;
        }
        var totalElapsed = PacTimerStore.getNumberKey(PacTimerStore.KEY_PAUSED_ELAPSED) + delta;
        var curLapDur = PacTimerStore.getNumberKey(PacTimerStore.KEY_CUR_LAP_PAUSED) + delta;

        // Close the current lap with its clock end time and active duration, then open the next lap
        var ends = PacTimerStore.getLapEnds();
        var durs = PacTimerStore.getLapDurs();
        var lastIdx = starts.size() - 1;
        while (ends.size() <= lastIdx) {
            ends.add(0);
        }
        while (durs.size() <= lastIdx) {
            durs.add(0);
        }
        ends[lastIdx] = nowEpoch;
        durs[lastIdx] = curLapDur;

        starts.add(nowEpoch);
        ends.add(0);
        durs.add(0);

        Storage.setValue(PacTimerStore.KEY_LAP_STARTS, starts);
        Storage.setValue(PacTimerStore.KEY_LAP_ENDS, ends);
        Storage.setValue(PacTimerStore.KEY_LAP_DURS, durs);
        Storage.setValue(PacTimerStore.KEY_PAUSED_ELAPSED, totalElapsed);
        Storage.setValue(PacTimerStore.KEY_CUR_LAP_PAUSED, 0);
        Storage.setValue(PacTimerStore.KEY_LAST_RESUME, nowEpoch);

        if (Attention has :vibrate) {
            Attention.vibrate([new Attention.VibeProfile(50, 80)]);
        }
        PacTimerStore.publishComplication();
        WatchUi.requestUpdate();
    }

    function resetStopwatch() as Void {
        Storage.setValue(PacTimerStore.KEY_RUNNING, false);
        Storage.setValue(PacTimerStore.KEY_PAUSED, false);
        Storage.setValue(PacTimerStore.KEY_PAUSED_ELAPSED, 0);
        Storage.setValue(PacTimerStore.KEY_CUR_LAP_PAUSED, 0);
        Storage.setValue(PacTimerStore.KEY_LAST_RESUME, 0);
        Storage.setValue(PacTimerStore.KEY_LAP_STARTS, [] as Array<Number>);
        Storage.setValue(PacTimerStore.KEY_LAP_ENDS, [] as Array<Number>);
        Storage.setValue(PacTimerStore.KEY_LAP_DURS, [] as Array<Number>);
        PacTimerStore.publishComplication();
        WatchUi.requestUpdate();
    }

    function openReminderMenu() as Void {
        var curMin = PacTimerStore.getReminderMin();
        var idx = 0;
        if (curMin == 15) {
            idx = 1;
        } else if (curMin == 30) {
            idx = 2;
        } else if (curMin == 60) {
            idx = 3;
        }
        var view = new PacTimerReminderView(idx);
        WatchUi.pushView(view, new PacTimerReminderDelegate(view), WatchUi.SLIDE_UP);
    }

    function onSelect() {
        if (PacTimerStore.isRunning()) {
            pauseStopwatch();
        } else if (PacTimerStore.isPaused()) {
            resumeStopwatch();
        } else {
            startStopwatch();
        }
        return true;
    }

    // Consume touchscreen taps so accidental screen touches cannot start or pause the stopwatch
    function onTap(clickEvent) {
        return true;
    }

    function onPreviousPage() {
        openReminderMenu();
        return true;
    }

    function onNextPage() {
        // DOWN records a lap while running (up to 4) or resets when paused, leaving BACK free to exit to watch face
        if (PacTimerStore.isRunning()) {
            recordLap();
            return true;
        }
        if (PacTimerStore.isPaused()) {
            resetStopwatch();
            return true;
        }
        return true;
    }

    function onMenu() {
        openReminderMenu();
        return true;
    }
}
