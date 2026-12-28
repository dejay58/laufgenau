using Toybox.Graphics as Gfx;
using Toybox.Lang as Lang;
using Toybox.WatchUi as Ui;
using Toybox.Communications as Comm;

// M0-Skeleton: empfängt den Kurs (COURSE_FORMAT.md) und zeigt Status.
// Kurslinie zeichnen, Fortschritt/Off-Route/Abbiege-Vibration: M4
// (braucht zusätzlich Position + ActivityRecording).
class CourseView extends Ui.View {

    var courseId = "";
    var totalMeters = 0;
    var pointCount = 0;

    function initialize() {
        View.initialize();
        Comm.registerForMessageCallback(method(:onCourseMessage));
    }

    function onCourseMessage(msg as Comm.Message) as Void {
        var data = msg.data;
        if (data instanceof Lang.Dictionary) {
            courseId = data.get("id") as String;
            totalMeters = data.get("totalM") as Number;
            var pts = data.get("points") as Array;
            pointCount = (pts != null) ? (pts.size() / 3) : 0;
        }
        Ui.requestUpdate();
    }

    function onUpdate(dc as Dc) as Void {
        dc.setColor(Gfx.COLOR_BLACK, Gfx.COLOR_BLACK);
        dc.clear();
        dc.setColor(Gfx.COLOR_WHITE, Gfx.COLOR_TRANSPARENT);
        var text = (pointCount > 0)
            ? "Kurs: " + courseId + "\n" + totalMeters + " m"
            : "RunningMaps\nKein Kurs — bitte\nin der App Route\nan die Uhr senden";
        dc.drawText(dc.getWidth() / 2, dc.getHeight() / 2,
                    Gfx.FONT_MEDIUM, text,
                    Gfx.TEXT_JUSTIFY_CENTER | Gfx.TEXT_JUSTIFY_VCENTER);
    }
}
