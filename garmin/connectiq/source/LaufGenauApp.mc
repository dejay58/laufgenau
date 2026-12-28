using Toybox.Application as App;
using Toybox.Lang as Lang;

// LaufGenau — Connect-IQ-Uhren-App für die Vivoactive 5.
// Datenformat: siehe ../COURSE_FORMAT.md (Vertrag mit der iPhone-App).
class LaufGenauApp extends App.AppBase {

    function initialize() {
        App.AppBase.initialize();
    }

    function onStart(state as Lang.Dictionary?) as Void {
    }

    function onStop(state as Lang.Dictionary?) as Void {
    }

    function getInitialView() as [Views] or [Views, InputDelegates] {
        return [new CourseView()];
    }
}
