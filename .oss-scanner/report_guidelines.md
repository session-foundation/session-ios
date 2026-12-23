# How we would like Session iOS reports written

## Layout and length

- One root cause per report. Aim for a page, plus the reproducer.
- Use these sections in this order: Summary, Attacker and impact, Root cause, Reproduction, Suggested
  fix.
- Open the Summary with one sentence that says who can do what to whom.

## What every report should state

- The commit that was scanned.
- Which adversary from the threat model is needed, and what they must already have: a Session ID,
  membership of a group, control of a service node, and so on.
- The path from the untrusted input to the faulty code, as file and function names.
- The severity, with the line of the threat model's scale that it rests on.
- The evidence. The app cannot run in the scanner's image, so quote the code at each step of the path.
  Where a piece can be run on Linux on its own, include that program and its output.
- The steps for a maintainer to confirm the problem in Xcode, or a Quick spec that would show it, marked
  as not run.
- Whether the defect is in the main app, the notification extension, the share extension or
  libsession.
- What was run and what was only read. If the full path was not exercised, name the step that was
  assumed.

## Style

- Start the title with the area: `Attachments: ...`, `Notifications: ...`, `Groups: ...`.
- Plain Markdown with short paragraphs. Put code, commands and output in fenced blocks.
- State facts plainly. Say so where something is uncertain.
