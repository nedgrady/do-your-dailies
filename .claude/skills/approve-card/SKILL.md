---
name: approve-card
description: Approve or reject a card branch that /work-card left in the Review list. Use when the user types /approve-card or says "approve" or "reject: <reason>" about a card in review.
---

# Approve or reject a card in review

Argument: a card name or branch, then `approve` or `reject: <reason>`. With no card given, list the cards in the Review list (board https://trello.com/b/1Uxqym6F/do-your-dailies) and ask which one.

Follow `AGENTS.md`: never change the terminal location, use `git -C`.

## Approve

1. Confirm the branch has no uncommitted changes (`git -C <worktree> status --short`) and that `main` has no uncommitted changes to files the branch touches. If either is dirty, stop and tell the user.
2. Merge into local `main` with `git -C C:\code\do-your-dailies merge --no-ff card/<slug>`. If it conflicts, abort the merge (`merge --abort`) and tell the user. Do not push.
3. Stop any API process you restarted by hand, then run `Worktree-Dev.ps1 Down -Branch card/<slug>`.
4. Move the card to Done with a comment naming the merge commit. Keep the evidence folder.
5. Reply in two sentences: merged, not pushed.

## Reject

1. Add the user's reason to the card as a comment and move it back to Doing.
2. Run the `work-card` loop again on the same branch and worktree (do not start a new slot), addressing the reason. Record new before/after evidence, regenerate `checks.json`, `report.md` and the review page, and hand over for review again.
3. If the reason is unclear, ask before changing code.
