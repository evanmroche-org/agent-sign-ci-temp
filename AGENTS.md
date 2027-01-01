# Rules for agents

Read [CONTRIBUTING.md](CONTRIBUTING.md) first. These rules keep CI free when many agents work at the same time.

## You work on a change

1. Run the tests of your part on your own machine before you push. The table "Checks" has the commands.
2. Open your pull request as a draft, and keep it a draft: `gh pr create --draft`. A draft runs no macOS job.
3. The job `check` of a draft is red when a macOS job did not run. That is no fault, so do not fix it. Fix the other red jobs.
4. Collect your changes, and push them together. Each push starts CI again.
5. When you are done, give the merge agent `<number>@<full commit>`. Push nothing after that. If you must, give the new
   commit.

Do not merge `main` into your branch only because `main` moved. Do it when the merge agent reports a conflict.

## You are the merge agent

Only one agent lands changes at a time. The steps are in "Land some pull requests together" in
[CONTRIBUTING.md](CONTRIBUTING.md#land-some-pull-requests-together).

1. Take the pull requests in the order in which they were ready. Use `batch.sh` for two or three, and `gh pr ready` for one.
2. Send a conflict or a fault back to the agent of that pull request. Do not turn off a test.
3. When `check` is green, send the owner the link to the batch. `release.sh` asks if the owner read the changes. Type `yes` only
   after the owner said so.
4. Tell the owner before the approval card comes, and which subject it must show.
5. Do not push to `main` yourself. Only `release.sh` does that. Do not make a release.
