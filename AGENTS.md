# Working on Rudiments Central

Use Ruby for Store scripts, submission checks and tests.

The first accepted submission reserves the Rudiment ID and records the contributor GitHub account IDs from its manifest. For an update, check the submitter against the contributor list from the last accepted version. Any current contributor may update that list or move the source to another repository. Record the source repository and exact commit for each version.

Automate the entire submission and release process, including first submissions from new contributors. Central verifies the submitter, builds and tests in isolation, and scans the dependencies and each final package. Only a successful result for every required check permits automatic merge and release of those exact artifacts. Add the version to the index after publishing the files. Report blocking findings to the author and retry transient scanner errors automatically. Routine submissions require no maintainer approval.

Keep worktrees and checks in the main checkout of the repository the work belongs to. A worktree goes to `.worktrees/<topic>`, a check (scripts, profiles, records, results) to `docs/evidence/<YYYY-MM-DD>-<topic>`, working notes to `docs/dev/`; all three are in `.gitignore`. From a worktree, write to the main checkout's `docs/dev` and `docs/evidence`: `git worktree remove` deletes everything inside the worktree. Do not create other folders next to the repository.
