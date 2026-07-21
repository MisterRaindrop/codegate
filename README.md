# CodeGate

CodeGate is a read-only delivery gate for Claude Code. It reviews a focused Git change for correctness, failure paths, clean and elegant structure, appropriate reuse, software design, and test quality, then asks Codex for one independent adversarial review.

CodeGate reports evidence and a recommended plan. It does not edit code during the review. The main Claude session may implement accepted findings only after the user explicitly authorizes execution.

## First use

Run Claude Code inside the Git repository that contains your work. Install CodeGate once:

```text
/plugin marketplace add MisterRaindrop/codegate
/plugin install codegate@codegate-marketplace
/reload-plugins
```

Then review your unfinished change:

```text
/codegate:review uncommitted
```

CodeGate returns confirmed findings, disagreements between Claude and Codex, residual risks, and a small execution plan. It changes no project code. In the next message, tell the main Claude session what it may implement, for example:

```text
按 CodeGate 计划执行，但不要新增类，保持公共 API 和错误码不变。
```

After Claude modifies and validates the code, run `/codegate:review uncommitted` again as the final gate.

## What it reviews

- staged, unstaged, and untracked source changes;
- one locally available commit;
- a diff from a locally available base branch;
- correctness, boundaries, errors, resources, concurrency, and compatibility;
- code cleanliness, readability, nesting, responsibilities, and side effects;
- opportunities to reuse semantically compatible project code;
- design cohesion, coupling, ownership, and dependency direction;
- meaningful tests and missing regression coverage;
- C/C++ and database/storage risks when relevant.

CodeGate rejects speculative style advice and overengineering. A suggestion to reuse or abstract code must show a matching contract and a measurable benefit.

## Prerequisites

Install Claude Code 2.1.212 or newer and Codex CLI 0.144.5 or newer, then authenticate Codex:

```sh
codex login
codex login status
```

CodeGate uses the existing Codex authentication. It never reads or manages API keys itself.

## Use

Review current uncommitted changes:

```text
/codegate:review
```

Review a commit:

```text
/codegate:review commit abc1234
```

Review changes against a base branch:

```text
/codegate:review base main
```

Add a focus without changing the target:

```text
/codegate:review uncommitted focus on failure paths, ownership, and unnecessary nesting
```

After the report, tell the main Claude session which findings to accept and which constraints to preserve. Invoke CodeGate again after the fixes for a final gate review.

## Review flow

```text
User invokes CodeGate
  -> deterministic Git and project discovery
  -> Claude performs the primary review
  -> Codex performs one synchronous, independent read-only adversarial review
  -> Claude verifies, rejects false positives, and merges findings
  -> CodeGate returns a report and execution plan
  -> user decides what Claude may change
```

## Safety and privacy

- Codex runs with a read-only sandbox and without approval escalation.
- The Codex session is ephemeral and ignores user configuration and execution-policy rules.
- CodeGate uses a private copy of the Git index so read-only discovery does not refresh repository index metadata.
- Git external-diff, textconv, clean/smudge/process filters, file-system-monitor helpers, replacement objects, and all Git transports are disabled for deterministic local-only inspection.
- Partial-clone and promisor repositories fail closed in the first release because ordinary Git reads can otherwise hydrate missing objects and mutate the object database. Materialize the repository outside CodeGate before review.
- A target fingerprint binds Claude's primary review to the exact target passed to Codex. A separate bounded repository-state fingerprint checks the Git-visible worktree, non-ignored untracked files, `HEAD`, and live Git index without reading unbounded file content. Both are rechecked before and after Codex runs; the Codex sandbox remains the primary write barrier.
- Claude's direct file-editing tools are disabled while the CodeGate Skill is active; the Skill also forbids write-capable shell actions.
- It does not build, test, install, fetch, commit, push, or open a pull request.
- Known credential and secret-file patterns in the selected change block the external review.
- Changed symbolic links, Git links/submodules, and nested-repository targets block external review so a reviewer cannot follow them outside the selected scope.
- If the selected target or live Git index changes between review stages, CodeGate rejects the result and asks the user to inspect the repository; it never attempts to restore user files.
- Codex may process the target diff and necessary repository context according to the user's Codex authentication and organization data policy. Review those policies before using CodeGate on proprietary code.

Path checks are a guardrail, not a secret scanner. They cannot detect credentials embedded in ordinary source files or sensitive files outside the selected change. Make sure the repository context is appropriate to send to Codex before invoking CodeGate.

## Limits

CodeGate cannot prove that software is defect-free. `PASS` means both reviewers completed and no blocking issue was found within the stated target and coverage. CodeGate itself does not run build, test, lint, formatter, sanitizer, coverage, or static-analysis commands; the main Claude session should run the project's existing validation after approved fixes. File count, changed-line count, total review bytes, and largest-file bytes all contribute to the single-pass coverage gate. Large changes may need to be split before a credible review is possible.

## Development

Load the plugin directly:

```sh
claude --plugin-dir ./plugins/codegate
```

Validate and test:

```sh
claude plugin validate --strict .
bash tests/run.sh
```

The repository intentionally keeps the Skill concise. Detailed review policy lives in its reference file and deterministic behavior lives in scripts.
