# Security policy

## Supported versions

Only the latest release of each app gets security fixes: the Mac app from
[GitHub Releases](https://github.com/vincentlauriat/AzPim/releases/latest) and the iPhone app from the
[App Store](https://apps.apple.com/app/id6846723918).

## Reporting a vulnerability

Report it privately with [GitHub's form](https://github.com/vincentlauriat/AzPim/security/advisories/new), in French or
English. Do not open a public issue.

Please include the app and its version, the steps, and what an attacker could do. Leave out real tokens and
identifiers of your organization.

AzPim is maintained by one person: there is no guaranteed response time and no bounty.

## In scope

- Tokens or local data readable by another user or app.
- A role activated, extended or ended without the user's confirmation, including through `azpim://` links and Shortcuts.
- The update channel: Sparkle feed, signature, DMG.

A flaw in Microsoft Entra ID, Azure or MSAL itself goes to
[Microsoft](https://msrc.microsoft.com/report/vulnerability). How AzPim protects tokens and data is described in the
README's [security model](README.md#11-security-model).
