# Security

Zinc runs a web server and a coding agent on your computer. If you find a way to misuse either one, please tell us in private first.

## Reporting

Open a [private report](https://github.com/bybrooklyn/Zinc/security/advisories/new) on GitHub. Only the maintainers can read it. Please don't open a public issue for it.

Tell us:

- the version (`zn version`) and your system,
- what somebody could do with it,
- the steps to see it happen.

Zinc is made by two people in their free time. We answer as soon as we can, fix it, and name you in the release notes if you want that. There is no bounty.

## Versions

Fixes go into the newest release. Older releases don't get them.

## What counts

- A command or a file that gets out of the sandbox.
- `zn chat` running something outside the sandbox that it should have asked about first, for example because a web page told it to.
- Reading logins, keys or files that Zinc says it keeps out.
- Using the server without its API key, from another computer or from a page in your browser.
- A download, a model file or an update that Zinc accepts although it was changed.
- Telemetry that sends more than [its page](docs/telemetry.md) says, or sends anything while it is off.

## What doesn't

- A command you allowed.
- Wrong or rude answers from the model.
- Something that needs your API key or your user account to begin with.
- What commands could do on Windows after somebody turned them on with `ZINC_WIN_COMMANDS=1`. They are off there until the sandbox is proven. (Do tell us in an issue what `zn sandbox-check` says.)
