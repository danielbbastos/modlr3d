# YouTube tutorial series

**Picking this up again? Start with `VIDEO_TODO.md` in this folder** — what is
published, what is still open, and the commands to redo or extend a video.
**Doing this on another project?** `MAKING_VIDEOS.md` is the portable playbook:
the method, the five pieces, and what to adapt for a different stack.

Three narrated tutorials — **sketching**, **shapes**, **materials** — recorded
from the live app on a dedicated landscape iPad simulator and composed at
1920×1080 with a chapter panel, a neural-voice narration and a music bed.

    python3 tutorial.py sketching      # take + compose + metadata
    python3 tutorial.py shapes --compose-only
    python3 tutorial.py materials --take-only

Outputs land in `marketing/youtube/`: `openshape3d-tutorial-<name>.mp4` and
`openshape3d-tutorial-<name>-metadata.md` (title, description with chapter
timestamps, tags, thumbnail text). Takes and build products stay in
`take-<name>/` here (gitignored).

A fourth video, **"Design a 3D-printable flowerpot with Claude or ChatGPT"**,
has its own script:

    python3 ai_flowerpot.py [--take-only | --compose-only]

Its setup chapters are slides over the idle recording; the modelling is
`ai_flowerpot_session.json` — the tool calls a real Claude session made
through `scripts/mcp_openshape3d.py` (captured with `OS3D_MCP_LOG`) —
replayed over the bridge at narration pace, one panel per call. To re-record
the session, see `docs/AI_MODELING_SETUP.md` and rebuild the JSON from the log.

A fifth, **"Ask Claude for a 3D-printable part — no CAD needed"**, is for people
who installed the Mac app from the store. It is cut after the fact from real
material rather than paced live: `python3 ask_claude.py <material-dir>` (the
docstring lists the stills, the `screencapture -V -l` window recording and the
timed `claude -p … --output-format stream-json` transcripts it expects).

## Narration rules and pronunciation guide

The voice (edge-tts, `common.VOICE`) reads exactly what it is given and
guesses at jargon — "fillet" can come out as the cooking fil-AY, "CAD" as
C-A-D. edge-tts takes plain text only (no SSML phonemes), so
`pronunciation.py` RESPELLS risky words in the text sent to the voice; the
panels, titles and YouTube text keep the real spelling. `common.synthesize`
applies it to every `say` line, and the clip cache keys on the respelled
text, so a guide change re-voices exactly the lines it touches.

Rules for every `say` line:

- Say CAD as one syllable that rhymes with "dad" (/kæd/), never the letters.
- A fillet is FILL-it (/ˈfɪlɪt/), never fil-AY.
- Write numbers and units as words ("forty-one millimeters", "six degrees",
  "point four"); part numbers as spoken ("six-oh-eight").
- New jargon goes into `GUIDE` before it goes into a script; `terms_in(line)`
  lists the entries a line uses.
- After changing a line, check it still fits its chapter: its clip must end
  before the next chapter starts (the timeline is fixed once a take is
  recorded).

| Term | Say it | IPA | Sent to the voice as |
|---|---|---|---|
| CAD | kad — one syllable, rhymes with dad | /kæd/ | cad |
| FreeCAD | free-kad |  | Free cad |
| AutoCAD | AW-toh-kad |  | Auto cad |
| Tinkercad | TINK-er-kad |  | Tinker cad |
| fillet, fillets | FILL-it (engineering), not fil-AY (cooking) | /ˈfɪlɪt/ | fillit |
| filleted | FILL-it-id |  | fillitid |
| filleting | FILL-it-ing |  | filliting |
| chamfer | CHAM-fer | /ˈtʃæmfər/ | (as written) |
| involute | IN-vuh-loot | /ˈɪnvəluːt/ | in-vuh-loot |
| LEGO | LEG-oh | /ˈlɛɡoʊ/ | Lego |
| IGES | EYE-jess |  | eye-jess |
| NURBS | nurbs, one word | /nɜːrbz/ | nurbs |
| B-rep | BEE-rep |  | bee-rep |
| Bézier | BEZ-ee-ay | /ˈbɛz.i.eɪ/ | Bez-ee-ay |
| STEP | step, the word (the file format) |  | step |
| 3MF | three-em-eff |  | three M F |
| OBJ | oh-bee-jay |  | O B J |
| GLB | gee-el-bee |  | G L B |
| DXF | dee-ex-eff |  | D X F |
| STL | ess-tee-el |  | (as written) |
| TPU | tee-pee-you |  | (as written) |
| PLA | pee-el-ay |  | (as written) |
| PETG | pee-ee-tee-gee |  | P E T G |
| OCCT | oh-see-see-tee |  | O C C T |
| OpenCASCADE | open cascade |  | Open Cascade |
| the reference app | shaper three-dee |  | Shaper three D |
| Fusion 360 | fusion three-sixty |  | Fusion three-sixty |
| Onshape | on-shape |  | On Shape |
| 3D | three-dee |  | three-D |
| helix | HEE-liks | /ˈhiːlɪks/ | (as written) |
| extrude | ik-STROOD | /ɪkˈstruːd/ | (as written) |
| mm | millimeters (never 'em em') |  | millimeters |
| ° | degrees |  | degrees |
| × | by |  | × |

Sources: Cambridge Dictionary (CAD), Wikipedia "Fillet (mechanics)",
Oxford English Dictionary (involute, Lego), Wikipedia "IGES" and "Bézier
curve". Re-voicing a recorded video is `project_tutorial.py <name>
--compose-only`: the recording is reused and only the narration changes.

## CAD basics — every tap shown

Ten how-to videos (fillet, chamfer, extrude & cut, revolve, sweep, loft,
twist, shell, pattern, mirror) where EVERY step is a real touch — nothing is
built over the bridge; the bridge is only read (world → screen via
`/v1/project`, and a check after each step that it did what it should).

    python3 action_tutorial.py fillet            # take + compose + metadata + thumbnail
    ./batch_actions.sh chamfer revolve …          # several in a row
    python3 action_tutorial.py fillet --compose-only

- `ActionTakeUITests` performs the touches and REPORTS each one
  (`vis:tap|double|drag`, window-normalised) before it lands, including
  palette buttons, keypad keys, menu items and bar buttons. `common.Control`
  records them into `timeline.json`, and `action_compose.py` draws a touch
  ring (a trail for drags) exactly where and when each finger landed.
- A script (`action_text.py`) is chapters of steps; each step has `do` (the
  caption top-left under the back button, and the panel's step list with
  done / current / next) and `say` (its own narration clip). The builders in
  `actions.py` yield the same step ids; a mismatch would desync narration and
  picture, so check with a stub run before a take.
- A step that does not land raises `Missed` and stops the take — no bridge
  fallback, so a video can never silently skip a step.
- Camera changes are taps too: `menu:ViewsMenu/<Isometric|Top|Front|…>` and
  the toolbar's Fit View.

Touch facts learned (2026-09-19):

- Edge picks: tap 8 pt inside the face next to the edge (`A.tap_edge`); exactly
  on a silhouette edge the tap can miss the body. A tap in a face's middle with
  Fillet armed picks all its edges.
- A body stays selected (blue) after Apply — tap empty grid before a view.
- Twist = select a top face, Transform ▸ Rotate, tap `GizmoRing-Y` (the
  angle field opens WITH its keypad — tapping the field again dismisses the
  tool), type the angle. Beyond ~30° per step the twisted walls fold.
- Loft needs its circle on another plane: Offset Plane from the top face
  (tap the face beside, not on, the square sketch — the fill wins the tap).
- A 5 mm path in an iso view can run off-screen: size the sweep path to what
  is visible, and `A.tap` Fit-Views first when a target is off-screen.
- Mirror is a menu under Transform (YZ Plane / XY Plane / Ground (ZX));
  Pattern's bar has Linear/Circular, Count, Spacing, and X/Y/Z.

Uploading to YouTube (Studio in Chrome): the file-upload tool caps 10 MB per
call, so split the mp4 into 9 MB chunks, feed them one per call to an
injected file input, join them into a `File` in the page (verify its SHA-256),
and hand it to Studio's `input[name=Filedata]`. Type the title and
description with real keystrokes (script-set text does not register). An
unverified channel cannot set custom thumbnails and has a daily upload cap
(the 10th upload in a day was refused).

## Shorts — "How do you model this?" on an iPhone

Ten vertical Shorts (spring, twisted vase, donut, bowl, hex nut, square to
round, bent pipe, gem, cube frame, ring) in the style of the "3D Modeling
Tip" Shorts: the finished part first under "How do you model a …?", then
every step of the build, then the part again and an end card. Shot UPRIGHT on
an iPhone so the Shorts show the phone app itself.

    python3 shorts.py spring                  # take + compose + metadata
    ./batch_shorts.sh vase donut …             # several in a row (all ten by default)
    python3 shorts.py spring --compose-only
    python3 shorts_contact.py VIDEO.mp4 sheet.png 1.5   # review: a frame every 1.5 s
    python3 shorts_probe.py OUTDIR             # explore by hand: one touch per curl (see its docstring)

- Own simulator `os3d-shorts` (iPhone 17 Pro Max, 440 × 956 pt), bridge 8933,
  control 8932 — `shorts.py` sets `OS3D_VIDEO_SIM / _POINTS / _ORIENTATION`
  and the ports before importing `common`, and ActionTakeUITests turns the
  phone to portrait when `OS3D_TAKE_ORIENTATION=portrait`.
- Touches: the same ActionTakeUITests, the builders in `shorts_actions.py`
  (class `P`: the phone's free viewport is right of the palette and above the
  bars; `look()` taps Look at Sketch when picking a plane did not turn the
  camera; drags are sized in screen points, then the typed dimension sets the
  real size). `orbit:` is an unreported one-finger drag for the reveal.
- Script: `shorts_text.py` — per step `(id, caption, say)`; `say` "" is a
  silent step. The hook line is its own clip.
- Edit (`shorts.py`): each step plays at the speed that fits its narration
  (≤ 3×; silent steps ≤ 4.5×), the recording is cropped of the status bar and
  home indicator and fitted to 1920 high on a blurred copy of itself; the hook
  is the reveal's orbit zoomed on the part (`focus`, the bodies' projected
  box). A caption goes in the top or lower band, whichever has less UI
  under it (edge detail in the frame) and no touch.

Phone facts learned (2026-09-19): the Helix sheet's fields are Form rows —
their accessibility frame is the whole row, and only the value box on the
right opens the keypad (`typeOnPad` taps 45 pt in from the row's right edge);
the aligned sketch camera on a new design is ≈ 94 pt/mm but after other work
it can be ≈ 5 pt/mm; Helix sweeps the circle round a coil that starts at the
profile (radius 12, pitch 8, 5 turns from a 4 mm circle makes a spring); the
mirror menu names the ground "Ground (ZX)"; the polygon's sides are
`PolygonSidesField`; Material presets are `MaterialPreset<Name>`.

## Ten project tutorials

Ten follow-along projects, the classics of CAD tutorials on YouTube: coffee
mug, chess pawn & rook, LEGO-style brick, name keychain, twisted vase, bolt &
nut with threads, spur gears, fidget spinner, ice cube tray and a
print-in-place hinged box.

    python3 project_tutorial.py mug --dry     # build it on the running app, no video
    python3 project_tutorial.py mug           # take + compose + metadata + thumbnail
    ./batch.sh chess vase bolt                # several in a row, one log each
    python3 contact.py mug <video.mp4> sheet.png   # one frame per chapter, for review

`projects.py` holds one builder per video: a generator that yields a chapter
id, then performs that chapter's steps. The dry run and the recorded take run
the same builder, so the geometry in the video is the geometry that was
checked (`--dry` ends with `/v1/check` on every body). Modelling goes over the
bridge; the touches are real — Start a Blank Design, tap a sketch region and
type the height on the keypad, the Text tool (keychain), a Material preset,
Export ▸ STL/3MF through the save panel, History. Each touch has a bridge
fallback, so a missed gesture shows the same result instead of derailing the
take. `projects_text.py` has the narration, chapter panels and YouTube text.
Outputs: `openshape3d-<slug>.mp4`, `-metadata.md` and a 1280×720
`-thumbnail.png`; the title card shows the finished model (a `/v1/screenshot`
taken at the end of the take). Set `OS3D_VIDEO_OUT` to write them somewhere
other than this checkout's `marketing/youtube/`.

Gotchas met on the way:

- `view.<orientation>` animates; a `view.fit` sent straight after cancels the
  turn. `M.view` waits 0.8 s between them.
- A body built by touch stays selected (gizmo, blue tint over its material)
  until a tap on empty grid.
- The save panel loads out of process for a few seconds, and a second export
  of `Untitled.stl` raises "Replace Existing Items?" — `save_sheet` waits for
  Save, then answers Replace.
- A take that dies mid-way must stop `recordVideo` and the test, or the next
  take cannot record on that device (`run_take` now does it in `finally`).
- The mug handle's sweep fails ("tool solid is invalid") with a 48-segment
  path; 30 segments builds.
- The bridge has no text op: the keychain's letters come from the Text tool by
  touch, and their extrude seeds from rasterising the glyph loops
  (`glyph_seeds`).

## How a take works

- **Touches** are performed by `openshape3dUITests/TutorialTakeUITests`
  (skipped unless `TEST_RUNNER_OS3D_TUTORIAL_TAKE=1`), remote-controlled over
  HTTP on port 8930: palette taps by element identity, viewport taps/drags
  by normalised window coordinates, keypad entry for dimensions. The host
  turns world millimetres into screen positions with `GET /v1/project`.
- **Modelling and camera** go over the DEBUG bridge (port 8931).
- **Pacing**: each chapter starts a `Timeline` segment and holds until its
  narration clip (edge-tts, `common.VOICE`) has played; `compose()` places
  the clips at those offsets.
- **Recording**: `simctl io recordVideo` on the simulator; the framebuffer is
  portrait-framed with rotated content, `compose()` transposes it upright.

## Simulator

`os3d-video` (an iPad Pro 13-inch (M5), iOS 26.5), created with `simctl create`
and switched to **Full Screen Apps** by `VideoSimSetupUITests`
(`TEST_RUNNER_OS3D_SIM_SETUP=1`): a fresh iPadOS 26 simulator opens apps in
floating windows. Build into a private DerivedData (`OS3D_VIDEO_DD`) so runs
never collide with the UI suite's builds on the shared simulators.

## Files

- `common.py` — bridge, control server, timeline, TTS, compose, metadata
- `scripts_text.py` — narration, chapter panels, titles/descriptions/tags
- `tutorial.py` — the three takes
- `ask_claude.py` — the store-user video, cut from real screenshots and a Mac window recording
- `ai_flowerpot.py`, `ai_flowerpot_session.json` — the AI-modelling video and the session it replays
- `probe*.py` — the touch-flow probes used while writing the takes
- `project_tutorial.py`, `projects.py`, `projects_text.py`, `batch.sh`, `contact.py` — the ten project tutorials
- `pronunciation.py` — the pronunciation guide the narration voice is given
- `action_tutorial.py`, `actions.py`, `action_text.py`, `action_compose.py`, `batch_actions.sh` — the every-tap CAD-basics videos
