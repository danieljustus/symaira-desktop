# Security Policy

## Supported versions

Security fixes are focused on the latest release and the `main` branch.

| Version | Supported |
| --- | --- |
| Latest release | Yes |
| `main` | Yes |
| Older releases | No |

## Reporting a vulnerability

Please do not report security vulnerabilities in public issues, pull requests, or discussions.

Use GitHub’s [Private Vulnerability Reporting](https://github.com/danieljustus/symaira-desktop/security/advisories/new) to send a confidential report. Include the affected version or commit, reproduction steps, impact, and any suggested mitigation. If the private reporting link is unavailable, contact the repository owner through GitHub and do not disclose exploit details publicly.

We will acknowledge valid reports, investigate them, and coordinate a fix and disclosure timeline with the reporter. Please allow reasonable time for remediation before public disclosure.

## Scope

Reports are in scope for everything this repository ships: Desktop (`symdesk`,
the SymDesk app, the document API and OCR worker) and Brain (`brain/`: the
`symbrain` gateway and its optional Browse, Operate, Scope and guard modules).
Brain modules each have their own security boundary.

### Brain gateway (`symbrain mcp`)

The gateway's job is least exposure at the profile/capability level. In scope:
a harness seeing or calling a tool, server or vault mode that its profile does
not expose; secret material escaping redaction into the audit log. See the
[Security notes](../brain/README.md#security-notes) section of the Brain README
for the full model.

### Brain Browse (`symbrowse`)

The Browse module renders pages written by others, so page content is
untrusted. In scope:

- hostile page content reaching the agent outside the prompt-injection
  boundary ([brain/browse/docs/injection.md](../brain/browse/docs/injection.md));
- a bypass of the SSRF guard ([brain/browse/docs/ssrf.md](../brain/browse/docs/ssrf.md))
  or of the domain allowlist ([brain/browse/docs/allowlist.md](../brain/browse/docs/allowlist.md));
- secrets escaping redaction into the action journal, traces or command output;
- cookies or storage state leaking from one session into another;
- takeover of a session while it is handed over to a human (2FA, CAPTCHA,
  approval).

### Brain Operate (`symoperate`)

In scope: any action performed outside the permission set granted with
`symoperate serve --grant` or the host's macOS privacy permissions.

### Explicit non-goals (Brain)

- Brain performs no call-time approval, risk scoring or human confirmation for
  the tools a profile does expose. That is the guard module's job
  (`symbrain guard`); report guard bypasses under the guard module.
- A remote `cdp_endpoint` configured by the operator is trusted by that
  operator. Behavior of the browser behind it is out of scope.
- A malicious or compromised harness process abusing tools its profile
  legitimately exposes.
