// -*- mode: Bluespec; -*-
/// Scenario tests for TranscriptAutoScroll.qnt. The first tests follow
/// App/Tests/AdvisorTests/TranscriptAutoScrollTests.swift on the pure
/// functions (content 1000, container 500, whole points); the others run
/// the actions of the small instance.
module TranscriptAutoScroll_test {
  import TranscriptAutoScroll(
    USE_CLAMP_CHECK = true,
    STOP_ON_JUMP = true,
    USE_ENTRY_HOLD = true,
    TOLERANCE = 24,
    REST_TOLERANCE = 8,
    CONTAINERS = Set(200, 300),
    HEIGHTS = Set(160, 240, 256, 320, 400),
    SCROLL_STEP = 8).* from "./TranscriptAutoScroll"

  pure def at(bottom: int): Viewport = { visibleBottom: bottom, contentHeight: 1000, containerHeight: 500 }
  pure def path(steps: List[int]): List[Report] =
    1.to(steps.length() - 1).fold(List(), (rs, i) => rs.append({ prev: at(steps[i - 1]), cur: at(steps[i]) }))

  run stopsWhenViewportMovesUpTest = assert(not(applyReports(true, false, path([1000, 900]))))

  run staysOffUntilViewportNearsBottomTest = assert(not(applyReports(true, false, path([1000, 900, 950]))))

  run resumesWithinOneLineOfBottomTest = assert(applyReports(true, false, path([1000, 900, 976])))

  run disablesAgainWhenGestureReversesFromBottomTest = assert(not(applyReports(true, false, path([1000, 900, 980, 940]))))

  run contentGrowthAloneDoesNotDisableFollowingTest =
    assert(applyReports(true, false, [{ prev: at(1000), cur: { ...at(1000), contentHeight: 1100 } }]))

  run containerResizeDoesNotCountAsUserScrollTest =
    assert(applyReports(true, false, [{ prev: at(1000), cur: { visibleBottom: 900, contentHeight: 1000, containerHeight: 400 } }]))

  run usesOneLineBottomToleranceTest = assert(isAtBottom(at(976)) and not(isAtBottom(at(975))))

  run aContentChangeScrollsOnlyWhileFollowingAndNotWhileTypingTest = all {
    assert(scrollsOnContentChange(true, false)),
    assert(not(scrollsOnContentChange(true, true))),
    assert(not(scrollsOnContentChange(applyReports(true, false, path([1000, 900])), false))),
  }

  run aSmallScrollUpWithinTheToleranceStopsTheFollowTest = assert(not(applyReports(true, false, path([1000, 997]))))

  /// #175: a scroll that ends within a few points of the bottom follows
  /// again; a wheel line (10 pt) up does not, also within the tolerance.
  run aScrollThatEndsWithinAFewPointsFollowsTest = all {
    assert(scrollEnded(false, false, at(992))),
    assert(not(scrollEnded(false, false, at(990)))),
    assert(isAtBottom(at(990))),
    assert(scrollEnded(true, false, at(900))),
  }

  /// #175: a feed whose content fits in the window follows.
  run aFeedThatFitsFollowsTest =
    assert(applyReports(false, false, [{ prev: at(900), cur: { visibleBottom: 500, contentHeight: 400, containerHeight: 500 } }]))

  /// #175: the interim line scrolls only a following feed, while the user
  /// does not type, and not after the user opens or closes a card.
  run anInterimChangeScrollsOnlyWhileFollowingTest = all {
    assert(scrollsToBottom(true, false, false)),
    assert(not(scrollsToBottom(false, false, false))),
    assert(not(scrollsToBottom(true, true, false))),
    assert(not(scrollsToBottom(true, false, true))),
  }

  /// #109: the clamp after a card at the bottom got shorter keeps the follow.
  run aCardThatShrinksAtTheBottomKeepsTheFollowTest =
    assert(applyReports(true, false, [
      { prev: at(1000), cur: { ...at(1000), contentHeight: 900 } },
      { prev: { ...at(1000), contentHeight: 900 }, cur: { ...at(900), contentHeight: 900 } },
    ]))

  /// A following feed at 400 in a 300 container: a card collapses, and the
  /// scroll view clamps; the feed still follows.
  action following = all {
    followsTail' = true,
    held' = false,
    onEntry' = false,
    vp' = { visibleBottom: 400, contentHeight: 400, containerHeight: 300 },
    editing' = false,
    reports' = List(),
    scrolled' = false,
    wasFollowing' = true,
    cause' = Start,
    wantsTail' = true,
    reading' = false,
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

  /// #175: a scroll up of a few points stops the follow; when the scroll
  /// ends there, the feed follows again.
  run aScrollThatEndsNearTheBottomFollowsAgainTest =
    following
      .then(userScroll(396))
      .expect(not(followsTail))
      .then(scrollEnd)
      .expect(followsTail and followAgrees)

  /// Review of #175: a wheel notch up ends a scroll within the tolerance, but
  /// further than a few points: the follow stays off (#109).
  run aWheelNotchUpStaysOffTest =
    following
      .then(userScroll(388))
      .then(scrollEnd)
      .expect(not(followsTail) and isAtBottom(vp) and followAgrees)

  run aScrollThatEndsAwayFromTheBottomStaysOffTest =
    following
      .then(userScroll(372))
      .then(scrollEnd)
      .expect(not(followsTail) and followAgrees)

  /// #175: the content gets shorter than the window, for example when a
  /// closed window opens again with an empty feed: the feed follows.
  run aFeedThatFitsFollowsAgainTest =
    following
      .then(userScroll(372))
      .then(contentChange(160))
      .expect(followsTail and followAgrees)

  /// #175: the interim line grows, and a following feed stays at the bottom.
  run anInterimChangeScrollsAFollowingFeedTest =
    following
      .then(layoutChange(320))
      .then(clamp)
      .then(interimChange(400))
      .expect(scrolled and vp.visibleBottom == 400)

  /// #175: after the user opens a card, the interim line does not move it;
  /// the next change of the content scrolls as before, and releases the hold.
  run anOpenedCardHoldsTheInterimLineTest =
    following
      .then(layoutChange(320))
      .then(clamp)
      .then(toggleCard(400))
      .expect(held and vp.visibleBottom == 320)
      .then(interimChange(400))
      .expect(not(scrolled) and vp.visibleBottom == 320 and followsTail)
      .then(contentChange(400))
      .expect(scrolled and vp.visibleBottom == 400 and not(held))

  /// Review of #175: a user who scrolls back to the bottom after opening a
  /// card ends the hold, so the interim line follows again.
  run aScrollBackToTheBottomEndsTheHoldTest =
    following
      .then(layoutChange(320))
      .then(clamp)
      .then(toggleCard(400))
      .expect(held)
      .then(userScroll(400))
      .expect(not(held) and followsTail and holdAgrees)

  /// #176: a jump stops the follow, also when its report has a new height, and
  /// the next line does not move the view.
  run aJumpStaysOnItsEntryTest =
    following
      .then(jump(308, 320))
      .expect(not(followsTail) and followAgrees)
      .then(contentChange(400))
      .expect(not(scrolled) and vp.visibleBottom == 308)

  /// #176: after a jump to the last page, a new line makes the lazy stack correct
  /// its height and move the view to the bottom: the feed still does not follow.
  run aLayoutShiftToTheBottomIsNoUserScrollTest =
    following
      .then(layoutChange(320))
      .then(clamp)
      .then(jump(320, 320))
      .then(layoutShift(400, 400))
      .expect(not(followsTail) and followAgrees)

  /// Review of #176: after a jump to the last page, a status line makes the
  /// window's feed shorter, then goes. The resize is no scroll.
  run aResizeAfterAJumpStartsNothingTest =
    following
      .then(jump(400, 400))
      .then(resize(200))
      .then(resize(300))
      .expect(vp.visibleBottom == 400 and not(followsTail) and followAgrees)

  /// Review of #176: a text selection scrolls the feed up, then down to the
  /// bottom, with no scroll phase.
  run aSelectionThatScrollsToTheBottomFollowsTest =
    following
      .then(selectionScroll(340))
      .expect(not(followsTail))
      .then(selectionScroll(400))
      .expect(followsTail and followAgrees)

  /// A jump stops a scroll that still moves: its end starts nothing.
  run theEndOfAScrollThatAJumpStoppedStartsNothingTest =
    following
      .then(jump(400, 400))
      .then(scrollEnd)
      .expect(not(followsTail) and followAgrees)

  /// Review of #176: a scroll down to the bottom follows, also when the height
  /// changes in the same report.
  run aScrollDownWithANewHeightFollowsTest =
    following
      .then(layoutChange(320))
      .then(clamp)
      .then(userScroll(300))
      .then(scrollDownAndGrow(380, 400))
      .expect(followsTail and followAgrees)

  /// #176: a jump to an entry on the last page moves nothing, and the feed stays
  /// there; a scroll that ends at the bottom follows again.
  run aJumpInPlaceStaysUntilAScrollEndsAtTheBottomTest =
    following
      .then(jump(400, 400))
      .expect(not(followsTail))
      .then(scrollBegin)
      .then(scrollEnd)
      .expect(followsTail and followAgrees)

  /// #176: a jump down to an entry on the last page ends at the bottom, and the
  /// feed still stays there.
  run aJumpDownToTheBottomStaysTest =
    following
      .then(userScroll(308))
      .then(jump(400, 400))
      .expect(not(followsTail) and followAgrees)

  /// A collapse at the bottom leaves the view at the bottom: no hold.
  run aCollapseAtTheBottomHoldsNothingTest =
    following
      .then(toggleCard(320))
      .expect(not(held) and holdAgrees)
}

/// The counterexample instance: with no clamp check, the clamp after a
/// collapse stops the follow (#109).
module TranscriptAutoScrollNoClampCheck_test {
  import TranscriptAutoScroll(
    USE_CLAMP_CHECK = false,
    STOP_ON_JUMP = true,
    USE_ENTRY_HOLD = true,
    TOLERANCE = 24,
    REST_TOLERANCE = 8,
    CONTAINERS = Set(200, 300),
    HEIGHTS = Set(160, 240, 256, 320, 400),
    SCROLL_STEP = 8).* from "./TranscriptAutoScroll"

  action following = all {
    followsTail' = true,
    held' = false,
    onEntry' = false,
    vp' = { visibleBottom: 400, contentHeight: 400, containerHeight: 300 },
    editing' = false,
    reports' = List(),
    scrolled' = false,
    wasFollowing' = true,
    cause' = Start,
    wantsTail' = true,
    reading' = false,
  }

  run theClampStopsTheFollowTest =
    following
      .then(layoutChange(320))
      .then(clamp)
      .expect(not(followsTail) and not(followAgrees))
}

/// The counterexample instance: a jump whose report has a new height keeps
/// the follow, so the next line pulls the view off the entry (#176).
module TranscriptAutoScrollNoJumpStop_test {
  import TranscriptAutoScroll(
    USE_CLAMP_CHECK = true,
    STOP_ON_JUMP = false,
    USE_ENTRY_HOLD = true,
    TOLERANCE = 24,
    REST_TOLERANCE = 8,
    CONTAINERS = Set(200, 300),
    HEIGHTS = Set(160, 240, 256, 320, 400),
    SCROLL_STEP = 8).* from "./TranscriptAutoScroll"

  action following = all {
    followsTail' = true,
    held' = false,
    onEntry' = false,
    vp' = { visibleBottom: 400, contentHeight: 400, containerHeight: 300 },
    editing' = false,
    reports' = List(),
    scrolled' = false,
    wasFollowing' = true,
    cause' = Start,
    wantsTail' = true,
    reading' = false,
  }

  run theNextLinePullsTheViewOffTheEntryTest =
    following
      .then(layoutChange(320))
      .then(clamp)
      .then(jump(308, 400))
      .expect(followsTail and not(jumpStaysOnEntry))
      .then(contentChange(400))
      .expect(scrolled and vp.visibleBottom == 400)
}

/// The counterexample instance: with no hold after a jump to the last page, a
/// resize starts the follow (#176).
module TranscriptAutoScrollNoEntryHold_test {
  import TranscriptAutoScroll(
    USE_CLAMP_CHECK = true,
    STOP_ON_JUMP = true,
    USE_ENTRY_HOLD = false,
    TOLERANCE = 24,
    REST_TOLERANCE = 8,
    CONTAINERS = Set(200, 300),
    HEIGHTS = Set(160, 240, 256, 320, 400),
    SCROLL_STEP = 8).* from "./TranscriptAutoScroll"

  action following = all {
    followsTail' = true,
    held' = false,
    onEntry' = false,
    vp' = { visibleBottom: 400, contentHeight: 400, containerHeight: 300 },
    editing' = false,
    reports' = List(),
    scrolled' = false,
    wasFollowing' = true,
    cause' = Start,
    wantsTail' = true,
    reading' = false,
  }

  run aResizeStartsTheFollowTest =
    following
      .then(jump(400, 400))
      .then(resize(200))
      .then(resize(300))
      .expect(followsTail and not(followAgrees) and not(entryKeepsOff))
}
