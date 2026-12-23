import Toybox.Application;
import Toybox.Application.Storage;
import Toybox.Attention;
import Toybox.Background;
import Toybox.Complications;
import Toybox.Graphics;
import Toybox.Lang;
import Toybox.System;
import Toybox.Time;
import Toybox.Timer;
import Toybox.WatchUi;

// Shared state helpers accessible from main app, glance, and background service
(:background, :glance)
module PacTimerStore {
    const KEY_RUNNING = "running";
    const KEY_START = "startEpoch";
    const KEY_SESSION_START = "sessionStart";
    const KEY_PREV_SESSION_START = "prevSessionStart";
    const KEY_LAST_ELAPSED = "lastElapsed";
    const KEY_INTERVAL = "intervalMin";
    const KEY_PAUSED_REM = "pausedRem";
    const KEY_PAUSED_ELAPSED = "pausedElapsed";
    const KEY_LAST_FG_ROLL = "lastFgRoll";

    const DEFAULT_MIN = 15;
    const MIN_INTERVAL = 5;
    const MAX_INTERVAL = 60;
    const STEP_MIN = 5;

    function isRunning() as Boolean {
        var val = Storage.getValue(KEY_RUNNING);
        return (val instanceof Boolean) ? val : false;
    }

    function getPausedRemSec() as Number {
        var val = Storage.getValue(KEY_PAUSED_REM);
        return (val instanceof Number && val > 0) ? val : 0;
    }

    function getPausedElapsedSec() as Number {
        var val = Storage.getValue(KEY_PAUSED_ELAPSED);
        return (val instanceof Number && val >= 0) ? val : 0;
    }

    function isPaused() as Boolean {
        return !isRunning() && getPausedRemSec() > 0;
    }

    function getStartEpoch() as Number {
        var val = Storage.getValue(KEY_START);
        return (val instanceof Number) ? val : 0;
    }

    function getSessionStartEpoch() as Number {
        var val = Storage.getValue(KEY_SESSION_START);
        return (val instanceof Number && val > 0) ? val : getStartEpoch();
    }

    function getPrevSessionStartEpoch() as Number {
        var val = Storage.getValue(KEY_PREV_SESSION_START);
        return (val instanceof Number && val > 0) ? val : 0;
    }

    function getLastElapsedSec() as Number {
        var val = Storage.getValue(KEY_LAST_ELAPSED);
        return (val instanceof Number && val > 0) ? val : 0;
    }

    function getIntervalMin() as Number {
        var val = Storage.getValue(KEY_INTERVAL);
        if (val instanceof Number && val >= MIN_INTERVAL && val <= MAX_INTERVAL) {
            return val;
        }
        return DEFAULT_MIN;
    }

    // Total elapsed seconds in the current focus session (live if running, frozen if paused, 0 if idle)
    function getElapsedSec() as Number {
        if (isRunning()) {
            var elapsed = Time.now().value() - getSessionStartEpoch();
            return (elapsed >= 0) ? elapsed : 0;
        }
        if (isPaused()) {
            return getPausedElapsedSec();
        }
        return 0;
    }

    // Remaining seconds until the next periodic reminder ping
    function getRemainingPingSec() as Number {
        var intervalSec = getIntervalMin() * 60;
        if (!isRunning()) {
            var pausedRem = getPausedRemSec();
            return (pausedRem > 0) ? pausedRem : intervalSec;
        }
        var elapsed = Time.now().value() - getStartEpoch();
        if (elapsed < 0) {
            return intervalSec;
        }
        var rem = intervalSec - (elapsed % intervalSec);
        return (rem == 0) ? intervalSec : rem;
    }

    // Publish "sessionStart:intervalSec" when active, or "" when paused/stopped, so PacMan updates its cherry
    function publishComplication(running as Boolean, sessionStart as Number, intervalMin as Number) as Void {
        try {
            var payload = running ? (sessionStart.toString() + ":" + (intervalMin * 60).toString()) : "";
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

    // Compact rounded duration for buzz prompts and idle summary (e.g. "15m", "1h", "1h 15m")
    function formatShortDuration(totalSec as Number) as String {
        var mins = (totalSec + 30) / 60;
        if (mins < 1) {
            mins = 1;
        }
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

// Background service: fires every intervalMin to remind you to reassess while keeping cherry pinned at start
(:background)
class PacTimerServiceDelegate extends System.ServiceDelegate {
    function initialize() { ServiceDelegate.initialize(); }

    function onTemporalEvent() as Void {
        if (!PacTimerStore.isRunning()) {
            Background.exit(null);
            return;
        }

        var nowEpoch = Time.now().value();
        var intervalMin = PacTimerStore.getIntervalMin();
        var intervalSec = intervalMin * 60;

        // If foreground view just rolled this ping over in the last 15s, skip duplicate wake
        var lastFg = Storage.getValue(PacTimerStore.KEY_LAST_FG_ROLL);
        if (lastFg instanceof Number && (nowEpoch - lastFg) < 15) {
            Background.exit(null);
            return;
        }

        // Advance next ping anchor, schedule exact next wake, and keep cherry pinned at session start
        var sessionStart = PacTimerStore.getSessionStartEpoch();
        var totalElapsed = nowEpoch - sessionStart;
        if (totalElapsed < intervalSec) {
            totalElapsed = intervalSec;
        }
        Storage.setValue(PacTimerStore.KEY_START, nowEpoch);
        try {
            Background.registerForTemporalEvent(new Time.Moment(nowEpoch + intervalSec));
        } catch (ex) {
        }
        PacTimerStore.publishComplication(true, sessionStart, intervalMin);

        // Prompt with total elapsed time; dismissing keeps tracking and repeating
        Background.requestApplicationWake(PacTimerStore.formatShortDuration(totalElapsed) + " - Reassess?");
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
        var intervalMin = PacTimerStore.getIntervalMin();

        dc.setColor(Graphics.COLOR_YELLOW, Graphics.COLOR_TRANSPARENT);
        dc.drawText(0, h / 2 - 22, Graphics.FONT_XTINY, "PAC TIMER", Graphics.TEXT_JUSTIFY_LEFT);

        if (running) {
            var elapsed = PacTimerStore.formatElapsed(PacTimerStore.getElapsedSec());
            dc.setColor(Graphics.COLOR_GREEN, Graphics.COLOR_TRANSPARENT);
            dc.drawText(0, h / 2 + 2, Graphics.FONT_SMALL, elapsed + "  (" + intervalMin + "m)", Graphics.TEXT_JUSTIFY_LEFT);
        } else if (paused) {
            var elapsed = PacTimerStore.formatElapsed(PacTimerStore.getPausedElapsedSec());
            dc.setColor(Graphics.COLOR_ORANGE, Graphics.COLOR_TRANSPARENT);
            dc.drawText(0, h / 2 + 2, Graphics.FONT_SMALL, "PAUSED  " + elapsed, Graphics.TEXT_JUSTIFY_LEFT);
        } else {
            dc.setColor(Graphics.COLOR_LT_GRAY, Graphics.COLOR_TRANSPARENT);
            dc.drawText(0, h / 2 + 2, Graphics.FONT_SMALL, "OFF  (" + intervalMin + "m)", Graphics.TEXT_JUSTIFY_LEFT);
        }
    }
}

// Main full-screen focus stopwatch UI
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
        // If a ping interval finishes while the app is open on screen, advance and buzz directly
        if (PacTimerStore.isRunning()) {
            var nowEpoch = Time.now().value();
            var intervalMin = PacTimerStore.getIntervalMin();
            var intervalSec = intervalMin * 60;
            if (nowEpoch - PacTimerStore.getStartEpoch() >= intervalSec) {
                Storage.setValue(PacTimerStore.KEY_START, nowEpoch);
                Storage.setValue(PacTimerStore.KEY_LAST_FG_ROLL, nowEpoch);
                try {
                    Background.registerForTemporalEvent(new Time.Moment(nowEpoch + intervalSec));
                } catch (ex) {
                }
                PacTimerStore.publishComplication(true, PacTimerStore.getSessionStartEpoch(), intervalMin);
                if (Attention has :vibrate) {
                    Attention.vibrate([new Attention.VibeProfile(75, 400)]);
                }
                if (Attention has :playTone) {
                    Attention.playTone(Attention.TONE_ALERT_HI);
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
        var intervalMin = PacTimerStore.getIntervalMin();

        // Title
        dc.setColor(Graphics.COLOR_YELLOW, Graphics.COLOR_TRANSPARENT);
        dc.drawText(cx, 38, Graphics.FONT_SMALL, "PAC TIMER", Graphics.TEXT_JUSTIFY_CENTER);

        // Main readout: live count-up when running, frozen when paused, or 00:00 when idle
        if (running) {
            var elapsed = PacTimerStore.formatElapsed(PacTimerStore.getElapsedSec());
            dc.setColor(Graphics.COLOR_GREEN, Graphics.COLOR_TRANSPARENT);
            dc.drawText(cx, cy - 28, Graphics.FONT_NUMBER_MEDIUM, elapsed, Graphics.TEXT_JUSTIFY_CENTER);

            dc.setColor(Graphics.COLOR_BLUE, Graphics.COLOR_TRANSPARENT);
            dc.drawText(cx, cy + 28, Graphics.FONT_XTINY, "PING EVERY " + intervalMin + "m", Graphics.TEXT_JUSTIFY_CENTER);
        } else if (paused) {
            var elapsed = PacTimerStore.formatElapsed(PacTimerStore.getPausedElapsedSec());
            dc.setColor(Graphics.COLOR_ORANGE, Graphics.COLOR_TRANSPARENT);
            dc.drawText(cx, cy - 28, Graphics.FONT_NUMBER_MEDIUM, elapsed, Graphics.TEXT_JUSTIFY_CENTER);

            dc.setColor(Graphics.COLOR_ORANGE, Graphics.COLOR_TRANSPARENT);
            dc.drawText(cx, cy + 28, Graphics.FONT_XTINY, "PAUSED", Graphics.TEXT_JUSTIFY_CENTER);
        } else {
            dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_TRANSPARENT);
            dc.drawText(cx, cy - 28, Graphics.FONT_NUMBER_MEDIUM, "00:00", Graphics.TEXT_JUSTIFY_CENTER);

            dc.setColor(Graphics.COLOR_LT_GRAY, Graphics.COLOR_TRANSPARENT);
            dc.drawText(cx, cy + 28, Graphics.FONT_XTINY, "PING EVERY " + intervalMin + "m", Graphics.TEXT_JUSTIFY_CENTER);

            var lastSec = PacTimerStore.getLastElapsedSec();
            if (lastSec > 0) {
                dc.setColor(Graphics.COLOR_DK_GRAY, Graphics.COLOR_TRANSPARENT);
                dc.drawText(cx, cy + 52, Graphics.FONT_XTINY, "LAST " + PacTimerStore.formatShortDuration(lastSec), Graphics.TEXT_JUSTIFY_CENTER);
            }
        }

        // START button icon (2 o'clock): orange Pause when running, green Play when paused/stopped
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

        // DOWN button (8 o'clock) & UP button (9 o'clock) icons based on state
        var dx = cx - 90;
        var dy = cy + 52;
        if (paused) {
            // Reset circular arrow at DOWN button
            drawBezelArc(dc, cx, cy, r, 198, 222, Graphics.COLOR_RED);
            dc.setColor(Graphics.COLOR_RED, Graphics.COLOR_TRANSPARENT);
            dc.setPenWidth(2);
            dc.drawArc(dx, dy, 8, Graphics.ARC_CLOCKWISE, 90, 180);
            dc.setPenWidth(1);
            dc.fillPolygon([[dx - 5, dy - 8], [dx + 1, dy - 12], [dx + 1, dy - 4]]);
        } else if (!running) {
            // Up/down chevrons to indicate 5-min ping interval adjustment when idle
            var ux = 22;
            var uy = cy;
            dc.setColor(Graphics.COLOR_LT_GRAY, Graphics.COLOR_TRANSPARENT);
            dc.fillPolygon([[ux, uy - 6], [ux - 6, uy + 4], [ux + 6, uy + 4]]);
            dc.fillPolygon([[dx, dy + 6], [dx - 6, dy - 4], [dx + 6, dy - 4]]);
        }
    }

    function drawBezelArc(dc, cx as Number, cy as Number, r as Number, startDeg as Number, endDeg as Number, color as Number) as Void {
        dc.setColor(color, Graphics.COLOR_TRANSPARENT);
        dc.setPenWidth(4);
        dc.drawArc(cx, cy, r - 3, Graphics.ARC_COUNTER_CLOCKWISE, startDeg, endDeg);
        dc.setPenWidth(1);
    }
}

// Confirmation screen shown on hold-UP to restore a previous session or undo a pause
class PacTimerUndoView extends WatchUi.View {
    var targetStart as Number;
    var title as String;

    function initialize(startEpoch as Number, heading as String) {
        View.initialize();
        targetStart = startEpoch;
        title = heading;
    }

    function onUpdate(dc) {
        dc.setColor(Graphics.COLOR_BLACK, Graphics.COLOR_BLACK);
        dc.clear();

        var cx = dc.getWidth() / 2;
        var cy = dc.getHeight() / 2;
        var r = cx;
        var elapsed = Time.now().value() - targetStart;
        if (elapsed < 0) {
            elapsed = 0;
        }

        // Title and preview of restored elapsed time
        dc.setColor(Graphics.COLOR_YELLOW, Graphics.COLOR_TRANSPARENT);
        dc.drawText(cx, 44, Graphics.FONT_SMALL, title, Graphics.TEXT_JUSTIFY_CENTER);

        dc.setColor(Graphics.COLOR_GREEN, Graphics.COLOR_TRANSPARENT);
        dc.drawText(cx, cy - 24, Graphics.FONT_NUMBER_MEDIUM, PacTimerStore.formatElapsed(elapsed), Graphics.TEXT_JUSTIFY_CENTER);

        dc.setColor(Graphics.COLOR_LT_GRAY, Graphics.COLOR_TRANSPARENT);
        dc.drawText(cx, cy + 32, Graphics.FONT_XTINY, "BACK TO CANCEL", Graphics.TEXT_JUSTIFY_CENTER);

        // Green START accent arc + play icon at 2 o'clock to confirm
        dc.setColor(Graphics.COLOR_GREEN, Graphics.COLOR_TRANSPARENT);
        dc.setPenWidth(4);
        dc.drawArc(cx, cy, r - 3, Graphics.ARC_COUNTER_CLOCKWISE, 18, 42);
        dc.setPenWidth(1);
        var sx = cx + 90;
        var sy = cy - 52;
        dc.fillPolygon([[sx - 6, sy - 8], [sx - 6, sy + 8], [sx + 8, sy]]);
    }
}

class PacTimerUndoDelegate extends WatchUi.BehaviorDelegate {
    var parentDelegate as PacTimerDelegate;
    var targetStart as Number;
    var swapPrev as Boolean;

    function initialize(parent as PacTimerDelegate, startEpoch as Number, shouldSwapPrev as Boolean) {
        BehaviorDelegate.initialize();
        parentDelegate = parent;
        targetStart = startEpoch;
        swapPrev = shouldSwapPrev;
    }

    function onSelect() {
        parentDelegate.restoreSession(targetStart, swapPrev);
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

    function startTimer(intervalMin as Number) as Void {
        var nowEpoch = Time.now().value();
        var intervalSec = intervalMin * 60;
        Storage.setValue(PacTimerStore.KEY_RUNNING, true);
        Storage.setValue(PacTimerStore.KEY_START, nowEpoch);
        Storage.setValue(PacTimerStore.KEY_SESSION_START, nowEpoch);
        Storage.setValue(PacTimerStore.KEY_INTERVAL, intervalMin);
        Storage.setValue(PacTimerStore.KEY_PAUSED_REM, 0);
        Storage.setValue(PacTimerStore.KEY_PAUSED_ELAPSED, 0);

        // Schedule exact target Moment so Garmin never fires immediately on first start
        try {
            Background.registerForTemporalEvent(new Time.Moment(nowEpoch + intervalSec));
        } catch (ex) {
        }
        PacTimerStore.publishComplication(true, nowEpoch, intervalMin);
        WatchUi.requestUpdate();
    }

    function pauseTimer() as Void {
        // Freeze remaining ping time and total session elapsed time, cancel wake, and hide cherry
        var nowEpoch = Time.now().value();
        var remSec = PacTimerStore.getRemainingPingSec();
        if (remSec < 1) {
            remSec = 1;
        }
        var sessionElapsed = nowEpoch - PacTimerStore.getSessionStartEpoch();
        if (sessionElapsed < 0) {
            sessionElapsed = 0;
        }
        Storage.setValue(PacTimerStore.KEY_RUNNING, false);
        Storage.setValue(PacTimerStore.KEY_PAUSED_REM, remSec);
        Storage.setValue(PacTimerStore.KEY_PAUSED_ELAPSED, sessionElapsed);
        try {
            Background.deleteTemporalEvent();
        } catch (ex) {
        }
        PacTimerStore.publishComplication(false, 0, PacTimerStore.getIntervalMin());
        WatchUi.requestUpdate();
    }

    function resumeTimer() as Void {
        var nowEpoch = Time.now().value();
        var intervalMin = PacTimerStore.getIntervalMin();
        var intervalSec = intervalMin * 60;
        var remSec = PacTimerStore.getPausedRemSec();
        if (remSec <= 0 || remSec > intervalSec) {
            remSec = intervalSec;
        }
        var elapsedSec = PacTimerStore.getPausedElapsedSec();

        // Back-date ping start and session start so elapsed time and dive-watch cherry exclude paused time
        var startEpoch = nowEpoch - (intervalSec - remSec);
        var sessionStart = nowEpoch - elapsedSec;
        Storage.setValue(PacTimerStore.KEY_RUNNING, true);
        Storage.setValue(PacTimerStore.KEY_START, startEpoch);
        Storage.setValue(PacTimerStore.KEY_SESSION_START, sessionStart);
        Storage.setValue(PacTimerStore.KEY_PAUSED_REM, 0);
        Storage.setValue(PacTimerStore.KEY_PAUSED_ELAPSED, 0);

        // Schedule exact wake Moment for remaining ping time (fall back to 5m minimum if Garmin rejects a shorter window)
        try {
            Background.registerForTemporalEvent(new Time.Moment(nowEpoch + remSec));
        } catch (ex) {
            try {
                Background.registerForTemporalEvent(new Time.Moment(nowEpoch + 305));
            } catch (ex2) {
            }
        }

        PacTimerStore.publishComplication(true, sessionStart, intervalMin);
        WatchUi.requestUpdate();
    }

    function resetTimer() as Void {
        // Snapshot the current session so hold-UP can undo this reset even after starting a new session
        var prevStart = PacTimerStore.getSessionStartEpoch();
        var lastElapsed = PacTimerStore.getElapsedSec();
        if (prevStart > 0) {
            Storage.setValue(PacTimerStore.KEY_PREV_SESSION_START, prevStart);
        }
        if (lastElapsed > 0) {
            Storage.setValue(PacTimerStore.KEY_LAST_ELAPSED, lastElapsed);
        }

        // Clear active/paused state back to idle so UP/DOWN can adjust ping interval again
        Storage.setValue(PacTimerStore.KEY_RUNNING, false);
        Storage.setValue(PacTimerStore.KEY_SESSION_START, 0);
        Storage.setValue(PacTimerStore.KEY_PAUSED_REM, 0);
        Storage.setValue(PacTimerStore.KEY_PAUSED_ELAPSED, 0);
        try {
            Background.deleteTemporalEvent();
        } catch (ex) {
        }
        PacTimerStore.publishComplication(false, 0, PacTimerStore.getIntervalMin());
        WatchUi.requestUpdate();
    }

    function restoreSession(targetStart as Number, swapPrev as Boolean) as Void {
        if (targetStart <= 0) {
            return;
        }
        var nowEpoch = Time.now().value();
        var intervalMin = PacTimerStore.getIntervalMin();
        var intervalSec = intervalMin * 60;

        // When restoring a reset session, stash any active session so you can undo the undo
        if (swapPrev) {
            var currentStart = (PacTimerStore.isRunning() || PacTimerStore.isPaused())
                ? PacTimerStore.getSessionStartEpoch()
                : 0;
            Storage.setValue(PacTimerStore.KEY_PREV_SESSION_START, currentStart);
        }

        // Restore targetStart as if it was never stopped/paused, and keep the periodic ping rhythm
        var elapsed = nowEpoch - targetStart;
        if (elapsed < 0) {
            elapsed = 0;
        }
        var remSec = intervalSec - (elapsed % intervalSec);
        if (remSec <= 0) {
            remSec = intervalSec;
        }
        var pingStart = nowEpoch - (intervalSec - remSec);

        Storage.setValue(PacTimerStore.KEY_RUNNING, true);
        Storage.setValue(PacTimerStore.KEY_SESSION_START, targetStart);
        Storage.setValue(PacTimerStore.KEY_START, pingStart);
        Storage.setValue(PacTimerStore.KEY_PAUSED_REM, 0);
        Storage.setValue(PacTimerStore.KEY_PAUSED_ELAPSED, 0);

        try {
            Background.registerForTemporalEvent(new Time.Moment(nowEpoch + remSec));
        } catch (ex) {
            try {
                Background.registerForTemporalEvent(new Time.Moment(nowEpoch + intervalSec));
            } catch (ex2) {
            }
        }

        PacTimerStore.publishComplication(true, targetStart, intervalMin);
        WatchUi.requestUpdate();
    }

    function adjustInterval(delta as Number) as Void {
        // Lock ping interval while running or paused
        if (PacTimerStore.isRunning() || PacTimerStore.isPaused()) {
            return;
        }
        var nextMin = PacTimerStore.getIntervalMin() + delta;
        if (nextMin < PacTimerStore.MIN_INTERVAL) {
            nextMin = PacTimerStore.MIN_INTERVAL;
        } else if (nextMin > PacTimerStore.MAX_INTERVAL) {
            nextMin = PacTimerStore.MAX_INTERVAL;
        }
        Storage.setValue(PacTimerStore.KEY_INTERVAL, nextMin);
        WatchUi.requestUpdate();
    }

    function onMenu() {
        // Prefer restoring a previously reset session; if paused with no prior reset, offer to undo the pause itself
        var prevStart = PacTimerStore.getPrevSessionStartEpoch();
        if (prevStart > 0) {
            WatchUi.pushView(
                new PacTimerUndoView(prevStart, "RESUME PREV?"),
                new PacTimerUndoDelegate(self, prevStart, true),
                WatchUi.SLIDE_UP
            );
            return true;
        }
        if (PacTimerStore.isPaused()) {
            var sessionStart = PacTimerStore.getSessionStartEpoch();
            if (sessionStart > 0) {
                WatchUi.pushView(
                    new PacTimerUndoView(sessionStart, "UNDO PAUSE?"),
                    new PacTimerUndoDelegate(self, sessionStart, false),
                    WatchUi.SLIDE_UP
                );
                return true;
            }
        }
        return false;
    }

    function onSelect() {
        if (PacTimerStore.isRunning()) {
            pauseTimer();
        } else if (PacTimerStore.isPaused()) {
            resumeTimer();
        } else {
            startTimer(PacTimerStore.getIntervalMin());
        }
        return true;
    }

    function onTap(clickEvent) {
        return onSelect();
    }

    function onPreviousPage() {
        adjustInterval(PacTimerStore.STEP_MIN);
        return true;
    }

    function onNextPage() {
        if (PacTimerStore.isPaused()) {
            resetTimer();
            return true;
        }
        adjustInterval(-PacTimerStore.STEP_MIN);
        return true;
    }
}
