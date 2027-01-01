# Rules for agents

Read [CONTRIBUTING.md](CONTRIBUTING.md) first. These rules keep CI free when many agents work at the same time. GitHub
confirms work that is already good. It is not the place to find out.

## You work on a change

1. Do one thing in each pull request. Add a test that fails without your change.
2. Run `.github/scripts/preflight.sh` on the final files, before you commit. It runs the CI jobs that your change can
   break, on your own machines. Fix what fails, and run it again. So nobody signs code that does not work.
3. When a screen changes, make its pictures, look at them, and put them in the pull request.
4. Read your whole diff again: no debug code, no secret, no file of another topic.
5. Commit, and push one time. Open the pull request as a draft, and keep it a draft: `gh pr create --draft`. A draft runs
   no macOS job.
6. Get an audit, as below.

The job `check` of a draft is red when a macOS job did not run. That is no fault, so do not fix it. Fix the other red jobs.
Do not merge `main` into your branch only because `main` moved. Do it when the merge agent reports a conflict.

## The audit

Another AI agent audits each pull request before it is ready.

- The auditor did not write any of the code. It gets the goal and the diff, and not your opinion of them.
- It looks for faults in correctness, security, and tests, and for untrue text. It runs what it can. It changes nothing.
- It ends with `PASS` or `FAIL` for the exact files: the tree from `git rev-parse <commit>^{tree}`.
- Fix each blocking fault. Then the new files need a new preflight and a new audit. After three failed audits, ask the
  owner.

## Ready

Put these two lines in the text of the pull request, each on a line of its own. The report of `preflight.sh` starts with
the first one. Add the whole report, the smaller findings of the audit, and what nobody tested:

```text
Preflight: <tree>
Audit: PASS <tree>
```

Then give the merge agent `<number>@<full commit>`, and push nothing after that. A new push needs a new preflight, a new
audit, and a new handover.

A pull request is not ready when a job failed or did not run, when a test was turned off, or when you only expect that it
works. Without a Mac, ask an agent that reaches one to run `preflight.sh` on your files.

## You are the merge agent

Only one agent lands changes at a time. The steps are in "Land some pull requests together" in
[CONTRIBUTING.md](CONTRIBUTING.md#land-some-pull-requests-together).

1. Run `.github/scripts/handover.sh <number>@<full commit>` for each pull request. Send it back when that fails, or when a
   Linux job of the draft is red.
2. Take the pull requests in the order in which they were ready. Use `batch.sh` for two or three. For one, run
   `gh pr ready <number>`. No other agent does that.
3. Send a conflict or a fault back to the agent of that pull request. Do not turn off a test.
4. When `check` is green, send the owner the link to the batch. `release.sh` asks if the owner read the changes. Type `yes` only
   after the owner said so.
5. Tell the owner before the approval card comes, and which subject it must show.
6. Do not push to `main` yourself. Only `release.sh` does that. Do not make a release.
