# ZoneBox live runtime ownership

This is the current construction drawing for live window interaction. docs/design.md is a historical MVP decision log, not the runtime spec.

## Who owns window writes

AppRuntime is the composition root. It owns:

- WindowMutationEngine: exclusive RuntimeMode plus the serial mutation queue
- live services (SnapEngine, DividerController, PinCenter, PinHoverMonitor, WorkspaceCenter, DragMonitor, HotkeyCenter) through narrow host protocols

Those services no longer take a concrete AppRuntime back-reference. They ask the host for mode, catalog, overlay, settings, and mutation. UI controllers such as Settings/Editor/menu bar still talk to AppRuntime because they are not live window writers.

Live modes are exclusive:

| Mode | Owner | May capture pointer | May write AX |
| --- | --- | --- | --- |
| idle | nobody | yes | yes |
| snapping | SnapEngine / Quick Snapper | yes | yes |
| dividing | DividerController | no | yes |
| pinningFollow | PinCenter while a pin is being dragged | no | raise only |
| organizing | WorkspaceCenter / organize | no | yes |
| editing | layout editor | no | no |

Divider, pin hover, pin follow/raise, workspace census, organize, and the editor all consult this gate. Reading isEditorOpen, isOrganizingWindows, or engine.isSessionActive is not the ownership model.

All AX frame writes and pin raises go through one WindowMutationQueue:

- one writer at a time
- session id + generation
- later generation for the same session wins
- cancel drops queued and in-flight writes
- timeout aborts a stalled writer so mouse-up can still land the latest frame

Divider's local drain loop is now a client of that global queue, not a second write owner.

## TCC boundary

Live mutation requires Accessibility. Pin mirroring also requires Screen Recording. Both are fail-closed:

- no Accessibility: no snap, divider drag, organize, workspace apply, or pin raise
- no Screen Recording: no pin mirror; the original window is unchanged

A successful private window-level call is not part of this architecture and is not a proof of always on top.

## Explicit non-guarantees

- Stage Manager and system Split View are not owned, restored, or synchronized.
- Spaces are not a first-class layout key. Display identity is.
- Pin is not a private window-level always-on-top implementation.

## Pin, as it actually works

Pin is a ScreenCaptureKit mirror plus a best-effort Accessibility raise of the source window.

- the mirror is click-through (ignoresMouseEvents = true)
- clicks, scrolling, and typing go to the original window
- Screen Recording is required
- raise is best-effort and can lose to full-screen apps, Stage Manager, and system tiling

Do not treat a green test suite or a successful CGS level write as proof that a foreign window is truly frontmost.

## Tests

Core tests can fail the execution contract without a TEST_HOST:

- RuntimeOwnershipTests: mode exclusion, latest-generation apply, divider mouse-up final frame, cancel
- SnapSessionReducerTests: the old SnapEngineTests file, which never tested SnapEngine

AppKit overlay visibility, ScreenCaptureKit mirrors, and real mouse-up on a foreign window remain manual.

## Pointer sampling baseline

With snapping enabled, DragMonitor samples the physical button at 30 Hz so a missed mouse-up can still finish a drag. Turning snapping off removes its event monitors and timer. Turning it back on restores them immediately.

Run `swift script/sample_process_activity.swift <ZoneBox-PID> 8` against the signed Debug app. Sample idle twice with snapping on, sample while continuously Shift-dragging a disposable window, then sample idle twice with snapping off. Use the same screen and settings for both builds. Check the drag session in `snap.jsonl` for the drop source and the final frame error.

On an Apple M1 running macOS 27.2.1, the following samples used one display and a separate Debug data directory. CPU is a percentage of one core. Wakeups are process-attributed interrupt wakeups per second. The idle figures are the means of two eight-second samples, and the drag figures are single eight-second samples.

| Scenario | CPU before | CPU after | Wakeups/s before | Wakeups/s after |
| --- | ---: | ---: | ---: | ---: |
| Idle, snapping on | 0.70% | 0.69% | 32.36 | 32.29 |
| Continuous drag | 13.72% | 16.19% | 34.75 | 30.73 |
| Idle, snapping off | 0.41% | 0.30% | 32.11 | 2.37 |

The post-change drag ended through the polling fallback. Its requested and observed frames matched after 300 ms. Repeat the drag run for comparisons of active CPU cost.
