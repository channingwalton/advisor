// -*- mode: Bluespec; -*-
/**
 * The unbounded async queue that feeds the Claude SDK its prompts.
 *
 * Source: sidecar/src/agent.ts, class AsyncQueue.
 *
 * The code state mirrors the three private fields: `items` (values that no
 * call took yet), `resolvers` (the calls of `next()` that wait, oldest first)
 * and `done`. A waiting call is a waiter id, which the model gives out in call
 * order. The abstract model is the call history: every pushed value
 * (`pushed`), the values that the calls of `next()` returned, in return order
 * (`delivered`), and the result of each call (`results`).
 *
 * The queue is correct when the calls get the values in push order, no value
 * is lost or given twice, and `end()` releases every waiting call with
 * `done`.
 *
 * Left out: the iterator objects (each `[Symbol.asyncIterator]()` call gives a
 * new one, but they share the three fields, so one stream of `next()` calls
 * covers them), and the promise machinery (a resolved call is a result in
 * `results`).
 */
module AsyncQueue {
  /// The values that a client can push.
  const VALUES: Set[int]
  /// `push` gives the value to a waiting call. False always keeps it in `items`.
  const PUSH_SERVES_WAITER: bool
  /// `end()` releases the waiting calls.
  const END_RELEASES: bool

  type WaiterId = int

  /// The result of one call of `next()`.
  type Result =
    | Waiting           // the promise is not settled
    | Value(int)        // { value, done: false }
    | Done              // { value: undefined, done: true }

  var items: List[int]
  var resolvers: List[WaiterId]
  var done: bool

  /// Every value that `push` accepted, in call order.
  var pushed: List[int]
  /// Every value that a call of `next()` returned, in return order.
  var delivered: List[int]
  /// The result of each call of `next()`, by waiter id.
  var results: WaiterId -> Result
  /// The id of the next call of `next()`.
  var nextWaiter: WaiterId
  /// How many values `push` handed straight to a waiting call.
  var handedOver: int
  /// Whether `end()` released a call that was already pending.
  var releasedByEnd: bool

  // ---------------------------------------------------------------- functional layer

  type Queue = { items: List[int], resolvers: List[WaiterId], done: bool }

  /// `push(item)`: give the value to the oldest waiting call, else keep it.
  pure def pushGoesToWaiter(q: Queue): bool = q.resolvers.length() > 0

  pure def applyPush(q: Queue, v: int): Queue =
    if (pushGoesToWaiter(q)) { ...q, resolvers: q.resolvers.slice(1, q.resolvers.length()) }
    else { ...q, items: q.items.append(v) }

  /// `end()`: mark the queue done and release every waiting call.
  pure def applyEnd(q: Queue): Queue = { ...q, done: true, resolvers: List() }

  /// `next()`: the result that the call gets at once (`Waiting` if it waits).
  pure def nextResult(q: Queue): Result =
    if (q.items.length() > 0) Value(q.items[0])
    else if (q.done) Done
    else Waiting

  pure def applyNext(q: Queue, w: WaiterId): Queue =
    if (q.items.length() > 0) { ...q, items: q.items.slice(1, q.items.length()) }
    else if (q.done) q
    else { ...q, resolvers: q.resolvers.append(w) }

  val queue: Queue = { items: items, resolvers: resolvers, done: done }

  // ---------------------------------------------------------------- state machine

  action init = all {
    items' = List(),
    resolvers' = List(),
    done' = false,
    pushed' = List(),
    delivered' = List(),
    results' = Map(),
    nextWaiter' = 0,
    handedOver' = 0,
    releasedByEnd' = false,
  }

  action push(v: int): bool = {
    val serves = PUSH_SERVES_WAITER and pushGoesToWaiter(queue)
    val q2 = if (PUSH_SERVES_WAITER) applyPush(queue, v) else { ...queue, items: items.append(v) }
    all {
      items' = q2.items,
      resolvers' = q2.resolvers,
      done' = q2.done,
      pushed' = pushed.append(v),
      delivered' = if (serves) delivered.append(v) else delivered,
      results' = if (serves) results.put(resolvers[0], Value(v)) else results,
      nextWaiter' = nextWaiter,
      handedOver' = if (serves) handedOver + 1 else handedOver,
      releasedByEnd' = releasedByEnd,
    }
  }

  action end: bool = {
    val q2 = if (END_RELEASES) applyEnd(queue) else { ...queue, done: true }
    all {
      items' = q2.items,
      resolvers' = q2.resolvers,
      done' = q2.done,
      pushed' = pushed,
      delivered' = delivered,
      results' = if (END_RELEASES) resolvers.foldl(results, (m, w) => m.put(w, Done)) else results,
      nextWaiter' = nextWaiter,
      handedOver' = handedOver,
      releasedByEnd' = (releasedByEnd or (END_RELEASES and resolvers.length() > 0)),
    }
  }

  /// A call of `next()` on an iterator of the queue.
  action callNext: bool = {
    val q2 = applyNext(queue, nextWaiter)
    val r = nextResult(queue)
    all {
      items' = q2.items,
      resolvers' = q2.resolvers,
      done' = q2.done,
      pushed' = pushed,
      delivered' = match r { | Value(v) => delivered.append(v) | _ => delivered },
      results' = results.put(nextWaiter, r),
      nextWaiter' = nextWaiter + 1,
      handedOver' = handedOver,
      releasedByEnd' = releasedByEnd,
    }
  }

  action step = {
    nondet v = VALUES.oneOf()
    any {
      push(v),
      end,
      callNext,
    }
  }

  // ---------------------------------------------------------------- invariants

  /// A value waits only when no call waits, and no call waits after `end()`.
  invariant noValueAndWaiterTogether: bool = and {
    not(items.length() > 0 and resolvers.length() > 0),
    done implies resolvers.length() == 0,
  }

  /// The waiting calls are exactly the calls whose result is `Waiting`, in call order.
  invariant waitersAreWaiting: bool = and {
    results.keys() == 0.to(nextWaiter - 1),
    resolvers.foldl(true, (ok, w) => ok and results.get(w) == Waiting),
    results.keys().forall(w => results.get(w) == Waiting implies resolvers.foldl(false, (f, x) => f or x == w)),
    resolvers.indices().forall(i => resolvers.indices().forall(j => i < j implies resolvers[i] < resolvers[j])),
  }

  /// The abstraction function: the calls get the values in push order, and
  /// the queue holds exactly the values that no call took. No value is lost
  /// or given twice.
  invariant fifo: bool = delivered.concat(items) == pushed

  /// A call gets `Done` only after `end()`, and only when no value waits.
  invariant doneOnlyAfterEnd: bool =
    results.keys().forall(w => results.get(w) == Done implies done)

  /// A later call never overtakes a waiting call: while the oldest call
  /// waits, every later call waits too.
  invariant noOvertake: bool =
    resolvers.length() > 0 implies results.keys().forall(w =>
      w > resolvers[0] implies results.get(w) == Waiting)

  // ---------------------------------------------------------------- observations

  /// A push went straight to a waiting call.
  observation pushedToWaiter: bool = handedOver > 0
  /// A call took a value that waited in `items`.
  observation tookBufferedValue: bool = delivered.length() > handedOver
  /// Two calls wait at the same time.
  observation twoWaiters: bool = resolvers.length() >= 2
  /// `end()` released a waiting call.
  observation endReleasedWaiter: bool = releasedByEnd
  /// A value waits after `end()`; the next call still gets it.
  observation valueAfterEnd: bool = done and items.length() > 0
}

/// The instance that `quint run` uses.
module AsyncQueueSmall {
  import AsyncQueue(VALUES = Set(1, 2, 3), PUSH_SERVES_WAITER = true, END_RELEASES = true).*
}

/// A counterexample instance: a call that waits never gets a value, and a
/// later call takes it. `quint run` must find a violation of `noOvertake`.
module AsyncQueueNoHandOver {
  import AsyncQueue(VALUES = Set(1, 2, 3), PUSH_SERVES_WAITER = false, END_RELEASES = true).*
}

/// A counterexample instance: a call still waits after `end()`, so the SDK
/// never sees the end of its prompts. `quint run` must find a violation of
/// `noValueAndWaiterTogether`.
module AsyncQueueNoRelease {
  import AsyncQueue(VALUES = Set(1, 2, 3), PUSH_SERVES_WAITER = true, END_RELEASES = false).*
}
