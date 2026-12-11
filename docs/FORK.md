# About this fork

This repository, `dustin-olenslager/immich-desktop-app-mac`, is a fork of
[Kartax/immich-desktop-app](https://github.com/Kartax/immich-desktop-app). The fork
turns Immich Desktop into a replacement for Apple Photos on macOS. Everything it adds
is also offered upstream as seven focused pull requests, so the maintainer can take
any of them and leave the rest.

This file is the hand-over guide: read it, then `AGENTS.md` and `CONTEXT.md`, and you
can continue the work without any other context.

## Branches

| Branch | Role |
|---|---|
| `main` | Mirror of upstream `main`. Never commit fork-only work here. |
| `feat/photos-replacement` | The fork's integration branch and the one used day to day. It is `main` plus every feature below. Releases and dev builds come from it. |
| `pr/*` | Seven themed branches cut from upstream `main`, one per upstream pull request. Used only to propose changes upstream. |

Remotes: `origin` is upstream (`kartax/immich-desktop-app`), `fork` is this repository.
Push only to `fork` (`git push fork <branch>`); never push to `origin`.

## Upstream pull requests

The original single pull request, [#32](https://github.com/Kartax/immich-desktop-app/pull/32),
was closed and replaced by these. Each shows the commits of the branch it builds on
until that one is merged, because GitHub can only target `main` from a fork.

| PR | Branch | Builds on | Contents |
|---|---|---|---|
| [#33](https://github.com/Kartax/immich-desktop-app/pull/33) | `pr/app-window` | `main` | App icon, Dock icon and main menu while a window is open, gallery opens at launch, remembered window frame |
| [#34](https://github.com/Kartax/immich-desktop-app/pull/34) | `pr/gallery` | `main` | Gallery redesign like the Immich web app, thumbnail disk cache |
| [#35](https://github.com/Kartax/immich-desktop-app/pull/35) | `pr/importing` | `pr/app-window` | Watched folders, device import, bulk import and Google Takeout, Apple Photos move, Share menu |
| [#36](https://github.com/Kartax/immich-desktop-app/pull/36) | `pr/library` | `pr/gallery` | Duplicates, people, tags, Recently Added, videos and Live Photos, Locked Folder |
| [#37](https://github.com/Kartax/immich-desktop-app/pull/37) | `pr/editing-sharing` | `pr/gallery` | Crop and edit, share links, export options, Shortcuts |
| [#38](https://github.com/Kartax/immich-desktop-app/pull/38) | `pr/system-integration` | `pr/gallery` | MCP server, Spotlight, desktop widget, offline albums, Finder trash fix |
| [#39](https://github.com/Kartax/immich-desktop-app/pull/39) | `pr/ai-descriptions` | `pr/gallery` | On-device photo descriptions with Apple Intelligence |

Shortcuts live in `pr/editing-sharing` because *Get Immich Photo Files* reuses the
export code. A few small helpers (the `description` parameter of `updateAsset`, the
`dateFallback` of `uploadFile`, `request()` no longer private, `GalleryOpenRequest`,
`search()`) appear as identical hunks in several branches so each one merges cleanly
on its own. `pr/importing` and `pr/gallery` both add `updateAssets(ids:isFavorite:)`;
that textual conflict is noted in #35's description.

Merging all seven (resolving conflicts with the integration branch's file) produces a
tree identical to `feat/photos-replacement`. Re-check this after changing either side:

```sh
git checkout -b tmp/combined origin/main
for b in app-window gallery importing library editing-sharing system-integration ai-descriptions; do
  git merge --no-ff -X theirs pr/$b
done
git diff --stat tmp/combined feat/photos-replacement   # expect no output
```

## Working in this fork

**New feature for the fork.** Branch from `feat/photos-replacement`, merge back, and
push with `git push fork feat/photos-replacement`.

**Offering a feature upstream.** Put it on a `pr/*` branch cut from upstream `main`
(or from the branch it builds on), keep it independent of unrelated features, and
make sure every commit compiles on its own. The check used for the seven branches:

```sh
for c in $(git rev-list --reverse <base>..pr/<name>); do
  git checkout -q --detach "$c" && xcodegen generate -q &&
  xcodebuild -project ImmichDesktop.xcodeproj -scheme ImmichDesktop \
    -destination 'platform=macOS' build-for-testing CODE_SIGNING_ALLOWED=NO >/dev/null 2>&1 \
    && echo "ok   $c" || echo "FAIL $c"
done
```

Fix a failing commit with a fixup commit and
`GIT_SEQUENCE_EDITOR=true git rebase -i --autosquash <base>`, then force-push the
`pr/*` branch to `fork` with `--force-with-lease`.

**Keeping up with upstream.** `git fetch origin`, fast-forward `main`, then merge
`main` into `feat/photos-replacement` and rebase each open `pr/*` branch onto its base.
When upstream merges a pull request, drop that branch and rebase the ones that built
on it onto `main`.

**Testing.** `xcodebuild … test CODE_SIGNING_ALLOWED=NO` runs the unit tests in
`Tests/`; see `AGENTS.md` for the exact command. Behaviour that needs a real server,
Finder or signing (File Provider, Photos access, widget, Locked Folder) was checked
by hand in a signed build and is described in each pull request's Testing section.

## Rules for contributors and agents

- Commit as the fork owner, with the GitHub no-reply address as the commit email so no
  personal address is published. Check `git config user.email` before committing.
- No AI attribution in commits, pull request descriptions or comments.
- Pushing branches, opening or closing pull requests, and releases need the fork
  owner's go-ahead each time.
- This repository is public. Never commit or paste server URLs, API keys, session
  tokens, library contents, screenshots of a private library, local file paths or
  personal email addresses into code, docs, commits or pull requests.
- Pull request descriptions follow the format of #33 to #39: what changes, why, how
  it was tested, which pull request it depends on, and the list of commits to review.

## History worth knowing

- The seven branches were cut on 2026-12-10 from upstream `main` at `cf6f0ed`.
- Before the split, about 30 local and 22 fork branches had accumulated. They were
  deleted after being saved to a private git bundle kept by the fork owner, not in
  this repository.
