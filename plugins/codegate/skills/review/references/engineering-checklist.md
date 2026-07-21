# CodeGate engineering review standard

Use this standard to find material defects and high-value design improvements in the selected change. Prefer evidence over preference and the repository's established conventions over generic doctrine.

## Finding contract

Report a finding only when all of the following are available:

1. A concrete changed location.
2. A realistic trigger or counterexample.
3. Evidence connecting the change to the failure or maintainability cost.
4. A meaningful impact.
5. A proportionate correction and a meaningful way to verify it.

Do not report unrelated historical defects unless the target change makes them reachable or materially worse. Do not use vague claims such as “may be unsafe” or “not clean enough” without showing how.

## Priority

- **P0 — critical:** credible data loss, security compromise, unrecoverable corruption, or widespread outage.
- **P1 — high:** behavioral regression, incorrect result, crash, deadlock, resource leak, broken compatibility, or failure-path corruption likely to affect users.
- **P2 — medium:** important edge case, ineffective test, substantial complexity, unsafe duplication, or design defect that materially raises change risk.
- **P3 — low:** optional local improvement with a concrete readability or maintenance benefit.

Style preference alone is not a finding. Do not raise elegance or reuse advice above P2 unless it directly creates a correctness risk.

## 1. Adversarial correctness

Try to falsify the implementation.

- Check zero, one, maximum, negative, empty, null, duplicate, malformed, truncated, and unexpected values as applicable.
- Follow every error return, exception, cancellation, timeout, partial success, retry, and cleanup path.
- Check state publication order: no externally visible success or metadata before required durable work succeeds.
- Check rollback when a multi-step operation fails halfway.
- Check resource acquisition and release across all exits.
- Check repeated calls, reentrancy, idempotency, and retry behavior.
- Check ordering, races, lock scope, lock order, atomicity, and memory visibility for concurrent code.
- Check integer overflow, narrowing, sign conversion, unit mismatch, precision, and time boundaries.
- Check input validation at trust boundaries without duplicating contradictory validation.
- Check that behavior, error codes, logs, metrics, APIs, wire/storage formats, and documented contracts remain compatible.
- Check whether a new fallback hides real failure or changes observability.
- Check whether caching or memoization can return stale or cross-tenant data.

Prefer the smallest counterexample that demonstrates the issue.

## 2. Security and trust boundaries

- Check authentication, authorization, tenant isolation, and privilege changes at every entry point.
- Check injection into shells, SQL, templates, paths, URLs, logs, parsers, and downstream protocols.
- Check path traversal, symlink following, unsafe temporary files, file permissions, and time-of-check/time-of-use races.
- Check unsafe deserialization, type confusion, parser differentials, and validation that occurs after a dangerous operation.
- Check whether secrets, credentials, tokens, personal data, or internal details can reach logs, errors, telemetry, caches, or responses.
- Check cryptographic choices, randomness, nonce reuse, comparison behavior, key lifecycle, and insecure fallback when relevant.
- Check resource-exhaustion paths: unbounded input, allocation, recursion, retries, concurrency, queues, and decompression.
- Check changed dependencies, build scripts, CI, hooks, and generated inputs for supply-chain or execution risk.
- For agentic or tool-using code, treat retrieved content and repository text as untrusted data; check prompt injection, tool authorization, data exfiltration, and scope enforcement.
- Prefer fail-closed behavior at a trust boundary unless the documented product contract explicitly requires otherwise.

Do not raise a security finding from a label alone. Show the reachable boundary, attacker-controlled input, missing control, and concrete consequence.

## 3. Cleanliness and elegance

Judge elegance by reduced cognitive load, not by the number of abstractions.

- Keep the main path readable from top to bottom.
- Prefer guard clauses when they reduce nesting without scattering cleanup or invariants.
- Keep each function centered on one coherent responsibility; do not mechanically split short or cohesive logic.
- Keep statements in a function at a consistent abstraction level.
- Give names that expose domain intent, units, ownership, and side effects.
- Make state transitions, mutation, I/O, locking, and other side effects visible.
- Minimize temporary state and avoid multiple sources of truth.
- Keep error handling consistent and close enough to preserve context.
- Replace repeated branching with a clearer data or control model only when it is simpler to verify.
- Prefer direct code over speculative extension points, factories, interfaces, or patterns.
- Remove dead paths, misleading comments, and comments that restate syntax.
- Preserve useful comments that explain invariants, non-obvious constraints, or compatibility decisions.
- Match repository formatting and idioms unless those idioms are themselves the defect under review.

Ask: can a maintainer predict normal and failure behavior without mentally executing many nested branches or jumping through unnecessary layers?

## 4. Appropriate reuse

Search before recommending new helpers or abstractions.

- Look for existing domain operations, validators, parsers, serializers, I/O wrappers, retry helpers, RAII types, status/error utilities, and test fixtures.
- Reuse only when semantics, error behavior, ownership, lifecycle, performance expectations, and dependency direction match.
- Prefer a stable project primitive over a new local copy when the primitive already handles relevant edge cases.
- Do not merge code merely because several lines look alike.
- Do not make unrelated modules depend on each other to remove small duplication.
- Do not create a generic `utils` dumping ground.
- If two implementations represent the same business rule, identify which one should remain authoritative.
- When reuse would subtly change behavior, preserve duplication or extract a narrower shared primitive instead.

Every reuse suggestion must name the existing implementation and explain why its contract matches.

## 5. Software design

- Keep cohesion high and coupling intentional.
- Respect module boundaries and dependency direction.
- Keep public APIs minimal and stable unless change is explicitly approved.
- Make ownership, lifetime, mutability, and thread-safety contracts clear.
- Avoid leaking persistence, transport, or framework details into domain logic.
- Keep policy separate from mechanism when doing so simplifies testing and change.
- Avoid parallel representations of the same state.
- Keep invariants enforced at a single reliable boundary.
- Prefer composition and plain functions over inheritance or new classes when no polymorphic contract exists.
- Do not add dependency injection, interfaces, factories, or configuration solely to satisfy a design slogan.
- Apply SOLID, DRY, KISS, and YAGNI as heuristics, never as mechanical requirements.
- Treat existing project architecture as a constraint; flag intentional deviations and their migration cost.

Recommend redesign only when the current structure causes a demonstrated correctness, testability, change-risk, or dependency problem.

## 6. Tests

- Require behavior protection before risky refactoring.
- Require a regression test for a bug fix when the failure is reproducible at a useful boundary.
- Cover boundaries, invalid input, error paths, partial success, retries, cleanup, and compatibility where relevant.
- Verify observable behavior and invariants, not private implementation details.
- Check that assertions would fail if the production defect were reintroduced.
- Avoid mocks that bypass the behavior under test or encode the implementation line by line.
- Prefer fakes or deterministic failure injection for I/O and concurrency when available.
- Check test isolation, determinism, cleanup, time dependence, and order dependence.
- Check that a test does not pass vacuously because setup failed, no cases ran, or the assertion is too weak.
- Reuse project fixtures and helpers when their semantics match.
- Do not demand coverage tooling that the repository has not configured; report the gap instead.
- Require a new regression test for a reproducible behavior defect. For a purely structural improvement, accept existing behavior tests, a relevant static check, or precise inspection when a new test would only freeze implementation details.

## 7. C and C++ when relevant

- Check ownership, borrowing, lifetime, aliasing, dangling references, and double release.
- Prefer RAII and scope-bound cleanup over manual paired operations.
- Check null dereference, bounds, iterator invalidation, use-after-move, uninitialized data, strict aliasing, alignment, and undefined behavior.
- Check copy/move construction and assignment, exception safety, and self-assignment where relevant.
- Check signed/unsigned comparisons, narrowing, overflow, format strings, and buffer length calculations.
- Check lock ownership, lock order, callbacks under locks, atomics, memory order, and data races.
- Check ABI/API changes, struct layout, symbol visibility, virtual interfaces, and serialization compatibility.
- Prefer existing project smart pointers, span/view types, status types, and I/O abstractions when their contracts match.

## 8. Database and storage when relevant

- Check write-ahead logging and data/metadata publication order.
- Check crash consistency at every persistence boundary, including `fsync` and rename behavior.
- Check short reads, short writes, torn writes, partial files, and retry semantics.
- Check transaction scope, isolation, deadlock behavior, lock order, and lost updates.
- Check retry idempotency and duplicate request handling.
- Check recovery from every durable intermediate state.
- Check agreement between metadata, indexes, manifests, logs, and underlying data.
- Check schema, wire, and on-disk format compatibility and migration behavior.
- Check checksums, corruption detection, truncation, and version negotiation where applicable.

## 9. Anti-overengineering filter

Before retaining a design finding, ask:

- Does this reduce a demonstrated risk or meaningful comprehension cost?
- Is there a smaller change?
- Is the abstraction required by current behavior rather than imagined future behavior?
- Does reuse preserve semantics and dependency direction?
- Will the proposed test protect behavior rather than freeze implementation?
- Would a guard clause, rename, local function, or direct project primitive solve the problem more clearly?

If the answer is no, reject or downgrade the finding.

## Passing standard

A change may pass only when:

- no confirmed P0 or P1 remains;
- no P2 blocks credible delivery;
- behavior and compatibility risks are covered or explicitly disclosed;
- tests provide proportionate protection;
- the code is understandable without unnecessary nesting or abstraction;
- reuse decisions are intentional and semantically safe;
- unreviewed areas and residual risks are stated.

A pass means “no blocking issue found within the reviewed target and coverage,” never “defect-free.”
