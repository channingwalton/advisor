// -*- mode: Bluespec; -*-
/**
 * When the live feed follows its tail: a user scroll up stops the follow, a
 * move down to the bottom starts it again, and a change of the layout never
 * stops it (#109). A change of the feed's content scrolls a following feed
 * to the bottom, but not while the user types in a field (#37).
 *
 * Source: App/Sources/Advisor/TranscriptAutoScroll.swift
 * (`TranscriptAutoScroll`, `TranscriptViewport`), and its calls in
 * TranscriptView.swift (`onScrollGeometryChange`, `onChange(of: feedContent)`).
 *
 * The code state is the one field, `followsTail`. The environment is the
 * scroll view's geometry (`vp`: the visible bottom, the content height and
 * the container height, in points), and whether a text field is in edit
 * (`editing`). Each action changes the geometry as one cause does, and
 * records the reports that `onScrollGeometryChange` gives for it
 * (`reports`, each a previous and a current viewport); `followsTail` is the
 * result of `viewportChanged` on each report in order. A change of the feed's
 * content records the result of `scrollsOnContentChange` (`scrolled`), and
 * its scroll to the bottom is a second report in the same action:
 * `proxy.scrollTo` runs in the same turn.
 *
 * The abstract model is the user's intent (`wantsTail`), from the cause of
 * each change, which the code does not see: the code infers a user scroll
 * from the geometry alone. The design rules: the feed follows its tail
 * exactly when the user wants it to; a following feed is at the bottom after
 * a change of its content, unless the user types.
 *
 * USE_CLAMP_CHECK = false removes the check that a user scroll starts
 * inside the content. That instance is a counterexample demo (#109): when a
 * card at the bottom gets shorter, the scroll view's clamp of the visible
 * bottom reads as a user scroll up, and the follow stops.
 *
 * Assumption: SwiftUI reports each change of geometry alone. It can put two
 * changes in one report (a scroll step and a change of the content), which
 * the spec leaves out.
 *
 * Left out: fractional points (the replay uses whole points), the content
 * itself (`Content`: a change of it is an action), and the animation of a
 * scroll.
 */
module TranscriptAutoScroll {
  /// true models the check `previous.visibleBottom <= previous.contentHeight`
  /// of `movedAway`.
  const USE_CLAMP_CHECK: bool
  /// `bottomTolerance`, in points.
  const TOLERANCE: int
  /// The container heights that a resize picks from.
  const CONTAINERS: Set[int]
  /// The content heights that a change picks from.
  const HEIGHTS: Set[int]
  /// The step of a user scroll, in points.
  const SCROLL_STEP: int

  /// `TranscriptViewport`.
  type Viewport = { visibleBottom: int, contentHeight: int, containerHeight: int }

  /// One `onScrollGeometryChange` report.
  type Report = { prev: Viewport, cur: Viewport }

  type Cause = Start | UserUp | UserDown | ContentChange | LayoutChange | Clamp | Resize | EditToggle

  /// `followsTail`.
  var followsTail: bool
  /// The scroll view's geometry.
  var vp: Viewport
  /// Whether an editable text field has the focus (`isEditingTextField`).
  var editing: bool
  /// The reports of the last action.
  var reports: List[Report]
  /// The result of `scrollsOnContentChange` in the last content change.
  var scrolled: bool
  /// The cause of the last change (abstract).
  var cause: Cause
  /// The user's intent (abstract).
  var wantsTail: bool

  // ---------------------------------------------------------------- functional layer

  /// `isAtBottom`.
  pure def isAtBottom(v: Viewport): bool = v.visibleBottom >= v.contentHeight - TOLERANCE

  /// `movedAway(from:)`.
  pure def movedAway(cur: Viewport, prev: Viewport): bool = and {
    cur.containerHeight == prev.containerHeight,
    cur.contentHeight == prev.contentHeight,
    not(USE_CLAMP_CHECK) or prev.visibleBottom <= prev.contentHeight,
    cur.visibleBottom < prev.visibleBottom,
  }

  /// `viewportChanged(from:to:)`.
  pure def viewportChanged(follows: bool, r: Report): bool =
    if (movedAway(r.cur, r.prev)) false
    else if (isAtBottom(r.cur) and r.cur.visibleBottom > r.prev.visibleBottom) true
    else follows

  /// `followsTail` after the reports, in order.
  pure def applyReports(follows: bool, rs: List[Report]): bool = rs.foldl(follows, viewportChanged)

  /// `scrollsOnContentChange(editingText:)`.
  pure def scrollsOnContentChange(follows: bool, editingText: bool): bool = follows and not(editingText)

  /// The visible bottom at the end of the content: the content's end, or
  /// the container's height when the content is shorter.
  pure def bottomOf(v: Viewport): int =
    if (v.contentHeight > v.containerHeight) v.contentHeight else v.containerHeight

  /// The positions that a user scroll can reach.
  pure def positions(v: Viewport): Set[int] = {
    val top = bottomOf(v)
    v.containerHeight.to(top).filter(p => (p - v.containerHeight) % SCROLL_STEP == 0 or p == top)
  }

  // ---------------------------------------------------------------- state machine

  action init = {
    nondet c = CONTAINERS.oneOf()
    nondet h = HEIGHTS.oneOf()
    val v = { visibleBottom: if (h > c) h else c, contentHeight: h, containerHeight: c }
    all {
      followsTail' = true,
      vp' = v,
      editing' = false,
      reports' = List(),
      scrolled' = false,
      cause' = Start,
      wantsTail' = true,
    }
  }

  /// Apply one action: the new geometry, its reports, and the intent.
  action change(v: Viewport, rs: List[Report], sc: bool, why: Cause, wants: bool): bool = all {
    followsTail' = applyReports(followsTail, rs),
    vp' = v,
    editing' = editing,
    reports' = rs,
    scrolled' = sc,
    cause' = why,
    wantsTail' = wants,
  }

  /// The user scrolls to `target`. A scroll starts inside the content: not while
  /// the visible bottom is past the end, before the scroll view clamps it.
  action userScroll(target: int): bool = {
    val v = { ...vp, visibleBottom: target }
    all {
      vp.visibleBottom <= bottomOf(vp),
      positions(vp).contains(target),
      target != vp.visibleBottom,
      if (target < vp.visibleBottom)
        change(v, List({ prev: vp, cur: v }), false, UserUp, false)
      else
        change(v, List({ prev: vp, cur: v }), false, UserDown, if (isAtBottom(v)) true else wantsTail),
    }
  }

  /// The feed's content changes (a line, a note, a card's text, state or
  /// activity), and its height becomes `h`. A following feed scrolls to the
  /// bottom in the same turn, unless the user types.
  action contentChange(h: int): bool = {
    val v1 = { ...vp, contentHeight: h }
    val r1 = if (h == vp.contentHeight) List() else List({ prev: vp, cur: v1 })
    val follows = applyReports(followsTail, r1)
    val sc = scrollsOnContentChange(follows, editing)
    val v2 = { ...v1, visibleBottom: bottomOf(v1) }
    val rs = if (sc and v2 != v1) r1.append({ prev: v1, cur: v2 }) else r1
    all {
      HEIGHTS.contains(h),
      change(if (sc) v2 else v1, rs, sc, ContentChange, wantsTail),
    }
  }

  /// The layout changes without a change of content (a card that expands
  /// or collapses): the height becomes `h`, and nothing scrolls.
  action layoutChange(h: int): bool = {
    val v = { ...vp, contentHeight: h }
    all {
      HEIGHTS.contains(h),
      h != vp.contentHeight,
      change(v, List({ prev: vp, cur: v }), false, LayoutChange, wantsTail),
    }
  }

  /// The scroll view clamps a visible bottom past the end of the content.
  action clamp: bool = {
    val v = { ...vp, visibleBottom: bottomOf(vp) }
    all {
      vp.visibleBottom > bottomOf(vp),
      change(v, List({ prev: vp, cur: v }), false, Clamp, wantsTail),
    }
  }

  /// The window resizes: the top of the visible part stays, so the visible
  /// bottom moves with the container's height, inside the content. A move
  /// down to the bottom is a move down, as a scroll is.
  action resize(c: int): bool = {
    val top = vp.visibleBottom - vp.containerHeight
    val moved = top + c
    val end = if (vp.contentHeight > c) vp.contentHeight else c
    val bottom = if (moved > end) end else if (moved < c) c else moved
    val v = { visibleBottom: bottom, contentHeight: vp.contentHeight, containerHeight: c }
    val r = { prev: vp, cur: v }
    all {
      vp.visibleBottom <= bottomOf(vp),
      c != vp.containerHeight,
      change(v, List(r), false, Resize,
        if (isAtBottom(v) and v.visibleBottom > vp.visibleBottom) true else wantsTail),
    }
  }

  /// A text field gets or loses the focus.
  action toggleEditing: bool = all {
    followsTail' = followsTail,
    vp' = vp,
    editing' = not(editing),
    reports' = List(),
    scrolled' = false,
    cause' = EditToggle,
    wantsTail' = wantsTail,
  }

  action step = {
    nondet h = HEIGHTS.oneOf()
    nondet c = CONTAINERS.oneOf()
    nondet target = positions(vp).oneOf()
    any {
      userScroll(target),
      contentChange(h),
      layoutChange(h),
      clamp,
      resize(c),
      toggleEditing,
    }
  }

  // ---------------------------------------------------------------- invariants

  /// The feed follows its tail exactly when the user wants it to.
  invariant followAgrees: bool = followsTail == wantsTail

  /// A following feed is at the bottom after a change of its content,
  /// unless the user types.
  invariant contentChangeEndsAtBottom: bool =
    (cause == ContentChange and followsTail and not(editing)) implies vp.visibleBottom == bottomOf(vp)

  /// A user scroll up always stops the follow, also within the tolerance.
  invariant scrollUpStops: bool = cause == UserUp implies not(followsTail)

  /// A change of the layout never stops the follow.
  invariant layoutKeepsFollow: bool =
    (cause == LayoutChange or cause == Clamp or cause == ContentChange) implies
      (followsTail == wantsTail)

  // ---------------------------------------------------------------- observations

  observation stoppedByScroll: bool = cause == UserUp and isAtBottom(vp)
  observation restartedByScroll: bool = cause == UserDown and followsTail
  observation scrolledToBottom: bool = cause == ContentChange and scrolled and reports.length() > 0
  observation noScrollWhileEditing: bool = cause == ContentChange and editing and not(scrolled) and wantsTail
  observation clamped: bool = cause == Clamp and followsTail
  observation shrankWhileFollowing: bool = cause == LayoutChange and followsTail and vp.visibleBottom > vp.contentHeight
  observation resizedToBottom: bool = cause == Resize and followsTail and reports.length() > 0 and not(isAtBottom(reports[0].prev))
  observation grewWhileScrolledUp: bool = cause == ContentChange and not(followsTail) and isAtBottom(vp)
}

/// The instance that `quint run` and the replay use: the code's tolerance
/// (24 points), and small heights.
module TranscriptAutoScrollSmall {
  import TranscriptAutoScroll(
    USE_CLAMP_CHECK = true,
    TOLERANCE = 24,
    CONTAINERS = Set(200, 300),
    HEIGHTS = Set(160, 240, 320, 400),
    SCROLL_STEP = 8).*
}

/// Counterexample demo: no clamp check in `movedAway` (#109).
module TranscriptAutoScrollNoClampCheck {
  import TranscriptAutoScroll(
    USE_CLAMP_CHECK = false,
    TOLERANCE = 24,
    CONTAINERS = Set(200, 300),
    HEIGHTS = Set(160, 240, 320, 400),
    SCROLL_STEP = 8).*
}
