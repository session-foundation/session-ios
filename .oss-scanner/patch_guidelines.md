# How we would like Session iOS patches made

## Size and scope of a fix

- Fix the root cause and keep the change narrow. No refactoring, renaming or reformatting of code the
  fix does not need.
- If the same mistake occurs at sibling call sites, fix those too, in a shared helper where one fits.
- Fix a defect in libsession in its own repository and give that as a separate patch.
- Say in the report that the patch was not compiled, because the image cannot build the app. Check its
  syntax with `swiftc -frontend -parse <file>`.

## Code style

- Match the file being changed.
- Follow the idioms of the module being changed. SwiftLint is configured but not used.
- Get services from the injected `Dependencies` container, not from singletons.
- Do not edit generated strings. Reuse an existing string, or say which new one is needed.
- Write a comment only for what the code cannot show: why this approach is needed, or an ordering or
  lifetime that a later change could break. Do not restate the code or describe the change.
- Write comments in complete sentences that make sense on their own.
- Do not name people in comments, tests or commit messages.

## Tests

- Add a Quick and Nimble spec to the module's test target, such as `SessionMessagingKitTests`. Follow the
  `describe`, `context` and `it` structure of the existing specs and mark it as not run.

## Branch and commit message

- Against `dev`.
- A plain imperative subject without a trailing period, at most 72 characters.
- One logical change per commit. Say in a short paragraph what was wrong and what the user-visible effect
  was.
- No attribution trailers.
