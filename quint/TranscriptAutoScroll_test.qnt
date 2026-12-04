// -*- mode: Bluespec; -*-
/// Scenario tests for TranscriptAutoScroll.qnt. The first tests follow
/// App/Tests/AdvisorTests/TranscriptAutoScrollTests.swift on the pure
/// functions (content 1000, container 500, whole points); the others run
/// the actions of the small instance.
module TranscriptAutoScroll_test {
  import TranscriptAutoScroll(
    USE_CLAMP_CHECK = true,
    TOLERANCE = 24,
    CONTAINERS = Set(200, 300),
    HEIGHTS = Set(160, 240, 320, 400),
    SCROLL_STEP = 8).* from "./TranscriptAutoScroll"

  pure def at(bottom: int): Viewport = { visibleBottom: bottom, contentHeight: 1000, containerHeight: 500 }
  pure def path(steps: List[int]): List[Report] =
    1.to(steps.length() - 1).fold(List(), (rs, i) => rs.append({ prev: at(steps[i - 1]), cur: at(steps[i]) }))

  run stopsWhenViewportMovesUpTest = assert(not(applyReports(true, path([1000, 900]))))

  run staysOffUntilViewportNearsBottomTest = assert(not(applyReports(true, path([1000, 900, 950]))))

  run resumesWithinOneLineOfBottomTest = assert(applyReports(true, path([1000, 900, 976])))

  run disablesAgainWhenGestureReversesFromBottomTest = assert(not(applyReports(true, path([1000, 900, 980, 940]))))

  run contentGrowthAloneDoesNotDisableFollowingTest =
    assert(applyReports(true, [{ prev: at(1000), cur: { ...at(1000), contentHeight: 1100 } }]))

  run containerResizeDoesNotCountAsUserScrollTest =
    assert(applyReports(true, [{ prev: at(1000), cur: { visibleBottom: 900, contentHeight: 1000, containerHeight: 400 } }]))

  run usesOneLineBottomToleranceTest = assert(isAtBottom(at(976)) and not(isAtBottom(at(975))))

  run aContentChangeScrollsOnlyWhileFollowingAndNotWhileTypingTest = all {
    assert(scrollsOnContentChange(true, false)),
    assert(not(scrollsOnContentChange(true, true))),
    assert(not(scrollsOnContentChange(applyReports(true, path([1000, 900])), false))),
  }

  run aSmallScrollUpWithinTheToleranceStopsTheFollowTest = assert(not(applyReports(true, path([1000, 997]))))

  /// #109: the clamp after a card at the bottom got shorter keeps the follow.
  run aCardThatShrinksAtTheBottomKeepsTheFollowTest =
    assert(applyReports(true, [
      { prev: at(1000), cur: { ...at(1000), contentHeight: 900 } },
      { prev: { ...at(1000), contentHeight: 900 }, cur: { ...at(900), contentHeight: 900 } },
    ]))

  /// A following feed at 400 in a 300 container: a card collapses, and the
  /// scroll view clamps; the feed still follows.
  action following = all {
    followsTail' = true,
    vp' = { visibleBottom: 400, contentHeight: 400, containerHeight: 300 },
    editing' = false,
    reports' = List(),
    scrolled' = false,
    cause' = Start,
    wantsTail' = true,
  }

  run aCollapseThenAClampKeepsTheFollowTest =
    following
      .then(layoutChange(320))
      .then(clamp)
      .expect(followsTail and vp.visibleBottom == 320 and followAgrees)

  run aContentChangeScrollsAFollowingFeedTest =
    following
      .then(userScroll(380))
      .expect(not(followsTail))
      .then(userScroll(400))
      .expect(followsTail)
      .then(contentChange(400))
      .expect(scrolled and vp.visibleBottom == 400)

  run noScrollWhileTypingTest =
    following
      .then(toggleEditing)
      .then(contentChange(400))
      .expect(not(scrolled) and followsTail and vp.visibleBottom == 400)
}

/// The counterexample instance: with no clamp check, the clamp after a
/// collapse stops the follow (#109).
module TranscriptAutoScrollNoClampCheck_test {
  import TranscriptAutoScroll(
    USE_CLAMP_CHECK = false,
    TOLERANCE = 24,
    CONTAINERS = Set(200, 300),
    HEIGHTS = Set(160, 240, 320, 400),
    SCROLL_STEP = 8).* from "./TranscriptAutoScroll"

  action following = all {
    followsTail' = true,
    vp' = { visibleBottom: 400, contentHeight: 400, containerHeight: 300 },
    editing' = false,
    reports' = List(),
    scrolled' = false,
    cause' = Start,
    wantsTail' = true,
  }

  run theClampStopsTheFollowTest =
    following
      .then(layoutChange(320))
      .then(clamp)
      .expect(not(followsTail) and not(followAgrees))
}
