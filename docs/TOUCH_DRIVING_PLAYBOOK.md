# Building a part BY TOUCH on the iPad simulator — playbook

Written 2026-09-04 while building parts
entirely through the palette on the iPad Pro 13" simulator (the
`mcp__Claude_Code_iOS_Simulator__control` tool: tap / touch_path /
touch2_path / text). Every coordinate below was verified that day on that
device in portrait. Companion: `docs/AGENT_CONTROL.md` (the bridge you
verify with).

## Coordinates

Tap space is 1032 × 1376 pt. `xcrun simctl io <UDID> screenshot f.png` is
2064 × 2752 px, so **pt = px / 2**. The tool's own screenshot is 1500 × 2000:
pt = px × 0.688. Always pass `udid`.

Palette, body mode (top to bottom; positions follow the rail's vertical
centring, so find them by id): Sketch (`SketchGroup`), Modify (`ModifyGroup`:
Extrude, Revolve, Sweep, Loft, Chamfer, Fillet, Shell, Replace Face,
Imprint Edge, Delete Face, then Union, Subtract and Intersect), Transform
(`TransformGroup`), Reference (`ConstructGroup`: Plane and Axis; a tap on
either lists its constructions below a divider in the same column. The
column is centred beside the rail, so Plane and Axis move up when it opens:
find them again before the next tap. Only in a window too short for the whole
column do Plane and Axis take the rail's place, with the constructions beside
them, the last ones behind `ReferenceMoreButton`. Another tap, or one on empty
canvas, folds them) and Measure (`MeasureButton`). Bottom-left corner: History (`HistoryButton`) and
Variables (`VariablesButton`) above Undo | Redo (`UndoButton`, `RedoButton`)
and Delete (`DeleteButton`); Items (`ItemsButton`) bottom right. Top bar:
View & Appearance (`ViewsMenu`, Zoom to Fit inside its View tab).

Sketch mode palette: Line (46,277) Rect (46,341) Circle (46,405) Arc
(46,469) Ellipse (46,533) Polygon (46,597) … Delete (45,1087). Header:
Exit Sketching is at (603,118) under "Sketching on plane", (686,118) under
"Sketching on ground plane"; Normal to Sketch (539,118) when the camera is
off-axis. Read the header from a screenshot before tapping.

Leaving a sketch with whole closed shapes selected (a shape just drawn still
is) arms Extrude on them; with one shape, the first tap on it keeps the tool. Open
lines and arcs go to Move/Rotate instead. Extrude, Revolve, Sweep and Loft
picked from Modify start on the closed shapes already selected. Loft also
starts from flat faces picked on several bodies, as its sections in tap order;
Cancel goes back to those faces. A tap on the fill around a hole just drawn
takes that fill, with the hole, instead.

Tool options float in a window 380 pt wide, opened with `ToolOptionsButton`.
The button is in one place at a time, which Settings ▸ Tool Settings Location
picks for every tool: beside the arrow's pills, beside the lit rail label, or
first in the top pill, before the tool's name. It falls back to the top pill
when a tool has no arrow or lit row, so find it by id.
The Result is a row of icons (`ExtrudeResult-Auto`, `-New Body`, `-Union`,
`-Subtract`, `-Intersect`); find controls there by id, the window moves.

Extrude: the Distance field (tap, type `*0+28`: it opens with the old value
and the caret at its end, and `*0+` makes any prefix vanish), End
(`ExtrudeEndMenu`) and Symmetric (`ExtrudeSymmetricToggle`). Positive
distance = along the sketch plane's normal (a face sketch's normal points
OUT of the body; the origin front plane's is +z).

Fillet/Chamfer: the size field (`BlendValueField`), applied live, or the pill
under the arrow (`ExtrudeArrowValue`): a size typed there applies the tool.
Cancel and Apply are in the pill at the top for every tool.

A tool started from the menu of a selected solid keeps that menu up with the
tool lit. Tapping the lit row puts the tool away and keeps the selection.

Union, Subtract and Intersect start with any number of bodies selected (two
must be on screen). A tap on a body, or on its row in Items, adds or removes
it. Subtract and Intersect have two sets: the first body goes in the first,
later ones in the second, and the round badge on each body
(`BooleanBadge-<name>`) moves it to the other. The result previews live; a
toggle per set (`BooleanKeepPrimary`, `BooleanKeepSecondary`; Union has only
the first) keeps the originals. Union needs all its bodies to hang together.
Changing the picks while "Computing…" shows drops the waiting Apply. In Edit
Tool, picking another of the three changes the step's kind; it closes, with
nothing applied, when that step or any before it in the history changes.

Several edges, faces and bodies can be selected at once: once something is
picked, touch taps add and remove; body rows in Items always do, except that
the only thing picked stays. The rail counts them under Cancel selection
(`CancelSelectionButton`), always in the order edges, faces, bodies.

## Aiming

Use the bridge, not pixels: `GET /v1/project?points=x,y,z;x,y,z` returns
the viewport point of any world point in the current camera, so a face tap,
an edge pick (`/v1/edges` midpoints) or a sketch point can be aimed exactly.
Set the camera with `POST /v1/command {"id":"view.front"}` etc. (the same
as the orientation cube), wait 0.8 s, then `view.fit`. `GET /v1/sketches`
dumps every sketch's plane and entities in sketch (u, v) mm — the truth
behind a drawn profile.

A tap picks a body edge, not the face beside it, within **10 pt** of the edge
for a finger or the Pencil and **5 pt** for a pointer. On a flat face the
touch reach is at most a quarter of the face's width there (never under
5 pt), so aim face taps at the middle. The reach also covers empty space just
outside a silhouette edge, so tap well clear of the body to deselect. With
Fillet or Chamfer open, a tap out there adds an edge that is not picked yet;
beside one already picked, it applies the tool like any tap on empty space.

## Sketching rules that cost a screenshot each to learn

- Grid snap is a fixed **0.5 mm in the sketch's local frame**; existing
  points, face corners and face edges within 0.35 mm win over the grid.
- Dimension edits grow about the CENTRE, so a dragged rectangle with an
  odd number of half-mm steps ends with corners at .25 positions. Use a
  typed-width rectangle as a SCALE reference, never as a position one.
- A face sketch's plane origin is the face centroid (arbitrary fraction),
  its axes rotated: read `/v1/sketches` and convert. World-exact half-mm
  positions are reachable only to within that fraction (0.02 mm here).
- **Origin plane picker tiles keep a constant size on screen**, at the
  origin, whatever the zoom, and follow the view: the ground tile lies in the
  quadrant nearest you and the two upright ones stand behind it, like the
  bottom and back faces of a cube with an edge toward you. For a sketch or a construction plane, a tap on
  one wins over a body in front of it. To re-enter an existing plane sketch:
  arm a sketch tool, `view.front`, tap the blue tile (screenshot it), then
  pinch out. A sketch tool tap on a plane coincident with an existing sketch
  CONTINUES that sketch.
- **Offset Plane** (Reference ▸ Plane) always needs a face or plane: tap an
  origin tile, a construction plane or a flat face; empty space only shows a
  hint. The new plane is centred on that reference, not on the tap. Drag the
  arrow (grid steps, either side), or tap its value and type one (confirming
  applies it). Tapping another reference keeps the distance.
- **Plane Parallel to Face at Point**: one tap on a face picks the face and
  the point, and shows the plane. Then drag the white dot (within 30 pt of it)
  or tap elsewhere on the model: the plane follows and stays parallel. Small
  violet dots are the snap points. Off the model the dot turns red and goes
  back when let go.
- **Plane Through Edge at Angle**: one tap on a straight edge picks it and the
  face it was tapped on, or a face beside it, to measure from; either may come
  first. Drag the ring arrow (5° steps) or tap its value and type (confirming
  applies it). Tapping another face the edge runs along keeps the angle.
- **Plane Through 3 Points**: tap a snap point (corner, middle of an edge,
  centre, sketch point) within 20 pt. A tap elsewhere on a body picks
  nothing: it lights the face under it violet and shows its snap points. Off
  the bodies, a tap by an edge or on a sketch curve does the same for that
  line. Each white dot can then be dragged to another snap point; between
  them it is red and goes back when let go. A face with no snap points to
  show takes any spot. So does the ground grid, but only for a tap while a
  point is still missing: a dot can't be dragged onto it.
- **Plane on Curve at Point**: one tap picks the curve and the spot. Drag the
  dot along it, or onto another curve; it stops at the ends and middle, or a
  circle's quarters. Position (%) is in the options.
- **Plane Perpendicular to Edge at Point**: one tap on a straight edge picks
  it and the spot. The dot then goes to any snap point or straight edge, by a
  drag or a tap on a snap point; the plane stays across the first edge. A tap
  along another edge takes that edge instead. Take back the edge or the point
  in the options and the other stays.
- **Midplane** lies between the middles of the two faces, wherever on them
  you tapped.
- The options list a plane's picks, each with an x that takes back only that
  one, and its drawn Size.
- **Axis Through 2 Points** works like Plane Through 3 Points: only snap points
  count, a tap elsewhere lights the face, edge or curve and shows its own, and
  each dot can be dragged to another. The axis runs a little past both.
- **Axis Perpendicular to Face at Point**: one tap on a flat face picks the
  face and the spot. Drag the dot anywhere on the model, or tap a snap point;
  the axis keeps its direction. A tap on another face turns the axis and leaves
  the dot; a tap on the dot, or on the face, takes back that one alone.
- **Axis Through 2 Planes** needs two flat faces that aren't parallel; a parallel
  second one is refused with a notice and the first stays.
- An axis is as long as what it came from plus a little, until you type or step
  its Length. Along Edge has no Length.
- Axes are drawn as dots and dashes, fainter where they are inside a solid.
- **Other planes and axes** (Reference ▸ Plane, Axis): an edge pick takes a
  straight body edge, a sketch line or side, an existing axis, or a world
  axis; Plane on Curve also takes sketch arcs, circles, ellipses and splines.
  The nearest within 16 pt of the tap wins, so a tap just outside the body
  still counts. Automatic axis reaches only 6 pt for a line, then takes the
  round face, then the flat face or construction plane; it never offers the
  origin tiles or world axes. Every pick is highlighted whole. Tapping it
  again removes it, except where the spot matters (a plane "at Point"): there a
  tap elsewhere on it moves the point. A face, plane or edge
  selected before the tool starts fills its first slot; in the tools above
  that take their picks in either order it fills the slot of its kind, and
  the point or the face beside the edge comes with it, as with a tap.
- A hidden (consumed) sketch cannot be tapped for Extrude: show it from
  the Items panel (773,54) → its eye icon.
- The sketch plane's origin has a dot and is a snap point on every plane,
  with guide points off too.
- Drawing with the Circle/Rect tool: the touch-down point is the anchor, and
  the Rectangle opens on **Center**: that point is its middle. Pick
  `RectangleType-diagonal` in the column beside the rail to drag corner to corner.
  Starting a drag ON an existing entity (within the pick tolerance, several
  mm at part zoom) EDITS it instead; a selected entity's gizmo ring (~66 pt
  around it) rotates. Deselect (tap empty), and start new geometry well
  away from existing entities — draw a concentric circle 30 mm off and drag
  it onto the centre by its gizmo handle (the move delta snaps to the grid).
- Line tool: tap the vertices; a tap within 1.2 mm of the start closes the
  loop. Auto-constraints are added and SOLVED per segment.
- Calibrate a screen→sketch mapping from a probe: two Line taps far apart,
  read both snapped endpoints from `/v1/sketches`, delete the probe. The
  snap adds ±0.25 mm per endpoint, so at 5 pt/mm expect ±0.4 % scale —
  good enough for a profile ≤ 100 mm; beyond that, dimension the sketch.
