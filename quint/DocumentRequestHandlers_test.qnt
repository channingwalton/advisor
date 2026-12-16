// -*- mode: Bluespec; -*-
/// Scenario tests for DocumentRequestHandlers.qnt. They follow
/// App/Tests/AdvisorTests/DocumentRequestHandlersTests.swift. Request 0 and
/// request 1 stand for the test's named requests.
module DocumentRequestHandlers_test {
  import DocumentRequestHandlers(
    BODIES = Set("partial", "answer", "late", "the whole answer"),
    REASONS = Set("sidecar crashed", "sidecar stopped"),
    MAX_ID = 4,
    USE_FAIL_ALL = true, SIDECAR_ANSWERS = true, QUIET_ODDS = 0, SETTLE_STEPS = 6,
  ).* from "./DocumentRequestHandlers"

  /// A sidecar failure fails and clears every document request; a late frame reaches nothing.
  run sidecarFailureFailsAndClearsEveryDocumentRequestTest =
    init
      .then(register)
      .then(register)
      .then(failAll("sidecar crashed"))
      .expect(and {
        handlers.size() == 0,
        delivered.get(0) == List({ body: "sidecar crashed", state: "failed" }),
        delivered.get(1) == List({ body: "sidecar crashed", state: "failed" }),
      })
      .then(receive(0, "late", "done"))
      .expect(delivered.get(0).length() == 1 and lateFrameDropped)

  /// A terminal answer releases its handler.
  run terminalDocumentAnswerReleasesItsHandlerTest =
    init
      .then(register)
      .then(receive(0, "answer", "done"))
      .then(receive(0, "late", "streaming"))
      .expect(and {
        handlers.size() == 0,
        delivered.get(0) == List({ body: "answer", state: "done" }),
      })

  /// req_sessions_answer_cancel: a removed handler gets no later frames.
  run reqSessionsAnswerCancelTest =
    init
      .then(register)
      .then(receive(0, "partial", "streaming"))
      .then(remove(0))
      .then(receive(0, "the whole answer", "done"))
      .expect(and {
        delivered.get(0) == List({ body: "partial", state: "streaming" }),
        handlers.size() == 0,
        status.get(0) == Removed,
      })

  /// A frame for one request does not reach another.
  run framesGoToTheirOwnRequestTest =
    init
      .then(register)
      .then(register)
      .then(receive(1, "answer", "done"))
      .expect(handlers == Set(0) and delivered.get(0) == List())

  /// The ids run out at MAX_ID.
  run registerStopsAtTheLastIdTest =
    init
      .then(register).then(register).then(register).then(register).then(register)
      .expect(nextId == 5)
      .then(register.fail())

  /// The sidecar's process ends: no frame can come, and `failAll` fails each
  /// open request.
  run theOpenRequestsFailTest =
    init
      .then(register)
      .then(register)
      .then(goQuiet(true))
      .expect(not(canReceive(0, "done")) and canFailAll)
      .then(failAll("sidecar crashed"))
      .expect(openRequests(status) == Set() and not(anyTaskCanRun))
      .then(tick)
}
