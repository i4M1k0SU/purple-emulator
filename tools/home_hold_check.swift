// When a finger held on an icon of the grid becomes editing, and which taps
// end the editing, run: ios32/HomeHold.swift and ios32/HomeTap.swift as the
// app compiles them, with this file for a main.
//
//   swiftc -parse-as-library ios32/HomeHold.swift ios32/HomeTap.swift tools/home_hold_check.swift
//
// A line a case: its name and what was answered. tests/checks/launcher.py
// builds and runs it and holds the lines to the ones written there
// (check_a_hold_on_an_icon_edits_the_grid and
// check_a_tap_off_the_icons_ends_the_editing).
import Foundation

@main
enum HomeHoldCheck {
    static func say(_ name: String, _ value: Any) {
        print(name.padding(toLength: 44, withPad: " ", startingAt: 0) + "\(value)")
    }

    static func main() {
        say("the hold's time and slack", (HomeHold.duration, HomeHold.slack))
        let still = HomeHold(from: CGPoint(x: 100, y: 200), began: 50)
        say("a finger that stays", (still.holding, still.done(at: 51.49), still.done(at: 51.5), still.due))
        var near = HomeHold(from: CGPoint(x: 100, y: 200), began: 50)
        near.moved(to: CGPoint(x: 106, y: 208))
        say("a finger that drifts 10 points", (near.holding, near.done(at: 51.49), near.done(at: 51.5)))
        var drifted = HomeHold(from: CGPoint(x: 100, y: 200), began: 50)
        drifted.moved(to: CGPoint(x: 107, y: 208))
        drifted.moved(to: CGPoint(x: 100, y: 200))
        say("...one that drifts 10.6 and comes back", (drifted.holding, drifted.done(at: 52)))
        var lifted = HomeHold(from: CGPoint(x: 100, y: 200), began: 50)
        lifted.lifted()
        say("...and one that lifts", (lifted.holding, lifted.done(at: 52)))

        // Two icons of 60 points side by side, 30 apart, with badges that
        // reach 8 points over their corners.
        let icons = [CGRect(x: 20, y: 100, width: 60, height: 60), CGRect(x: 110, y: 100, width: 60, height: 60)]
        func ends(_ x: CGFloat, _ y: CGFloat) -> Bool {
            HomeTap.endsEditing(at: CGPoint(x: x, y: y), icons: icons, reach: 8)
        }
        say("a tap on an icon, its corner, its badge", (ends(50, 130), ends(20, 100), ends(169, 101), ends(13, 93)))
        say("...the other icon, and its badge's edge", (ends(140, 130), ends(102, 92)))
        say("a tap just past a badge's reach", (ends(11.9, 130), ends(50, 91.9), ends(178, 130)))
        say("...between two icons, on a name, below", (ends(95, 130), ends(50, 175), ends(100, 600)))
        say("...and on a grid with no icons", HomeTap.endsEditing(at: CGPoint(x: 50, y: 130), icons: [], reach: 8))
    }
}
