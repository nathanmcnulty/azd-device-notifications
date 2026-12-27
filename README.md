# Device notifications for Microsoft Entra and Intune

This template tells users and administrators when:

- a device is registered in Microsoft Entra ID;
- a device is enrolled in Microsoft Intune; or
- an Intune device changes to a problem state such as noncompliant, error, grace period, or unknown.

Notifications can go to the device owner, an administrator, or both. Supported destinations are a personal Teams message, a Teams Workflow, and email from one shared mailbox.

> [!WARNING]
> The latest published stable release is `v1.0.0`. Its publication does not establish production readiness or recipient-route acceptance. Use `main` for review and test deployments only, and prove every selected notification route before enabling collection. The solution detects and notifies; it does not remediate devices.

> [!IMPORTANT]
> This solution only detects and notifies. It never deletes, disables, retires, or wipes a device, changes compliance, or performs another remediation action.

## How setup works

Collection starts **paused**. Nothing is polled until an administrator has reviewed the scope and proved the selected notification paths.

```mermaid
flowchart LR
    A[Choose test users or groups] --> B[Deploy with azd up]
    B --> C[Finish Teams or email setup]
    C --> D[Send protected test notifications]
    D --> E{Messages arrived?}
    E -- No --> C
    E -- Yes --> F[Enable collection]
    F --> G[Run real device-event tests]
```

## Contributor validation

Repository validation requires PowerShell 7.6 or later and Pester 6.2.0 or later. GitHub Actions pins Pester 6.2.0. Run `./scripts/Test-Repository.ps1` for the complete offline validation gate.

## Before you begin

Start with test users or a test group. Decide which notification path you will prove before you enable collection.

Install:

- [Azure Developer CLI](https://learn.microsoft.com/azure/developer/azure-developer-cli/install-azd)
- [Azure CLI](https://learn.microsoft.com/cli/azure/install-azure-cli)
- [PowerShell 7.6 or later](https://learn.microsoft.com/powershell/scripting/install/installing-powershell)

Node.js and npm are not required on administrator workstations. The reviewed, ready-to-run Function code—including its application, Azure SDK, and native Teams SDK dependencies—is included in [`function-package`](function-package). `azd` deploys it without running npm or building source code. The readable TypeScript source remains in [`src`](src) for review by people or coding agents.

If you use email, install the Exchange Online PowerShell module:

```powershell
Install-Module ExchangeOnlineManagement -Scope CurrentUser
```

If you use personal Teams messages, install Microsoft Graph PowerShell authentication:

```powershell
Install-Module Microsoft.Graph.Authentication -RequiredVersion 2.42.0 -Scope CurrentUser
```

The personal Teams install and cleanup helpers import Microsoft.Graph.Authentication 2.42.0 explicitly. This administrator-side module is not part of the deployed Node.js Function package.

### Administrator access

| Access | Why it is needed |
|---|---|
| Azure Owner, or Contributor plus User Access Administrator | Create Azure resources and managed-identity assignments |
| Privileged Role Administrator | Assign the exact Microsoft Graph application permissions |
| Teams Administrator | Upload the custom Teams app to the organization catalog and control its availability and installation when personal messages are selected |
| Teams Workflow owner | Own the administrator channel or chat Workflow |
| Exchange Administrator | Limit email sending to one shared mailbox |

The Azure CLI, Azure subscription, and `azd` environment must use the same tenant. Normal operating-system or browser sign-in is used; device-code authentication is not used. See [Identity and permissions](docs/identity-and-permissions.md) for the exact roles and runtime permissions.

## Choose where messages go

| Destination | Recipient | What you prepare |
|---|---|---|
| Personal Teams message | Device owner | Upload the generated Teams app to the organization catalog, then make it available to and install it for test users |
| Teams Workflow | Administrators | Create the Workflow, add a co-owner, and copy its callback URL before `azd up` |
| Shared-mailbox email | Owners or administrators | Choose one shared mailbox; setup limits the app to that mailbox |

Choose the personal Teams bot when owners should receive notifications inside Teams. Choose email when you prefer mailbox delivery without Bot Service or a custom Teams app. You may enable both. The bot resources are created only when personal Teams messages are selected.

At least one route is required. An administrator route is strongly recommended. Empty user and group lists mean **all discovered users**, so the setup wizard requires an explicit all-users confirmation.

## Deploy

Use the default branch only for review and test deployments:

```powershell
azd init -t nathanmcnulty/azd-device-notifications && azd up
```

The `azd` hooks run the interactive setup wizard and the post-deploy delivery check.

The setup wizard asks you to:

1. Choose users, groups, or explicitly confirm all users.
2. Choose owner and administrator notification paths.
3. Enter the required Teams Workflow or email details.
4. Choose whether existing recent enrollments should generate messages. The recommended first-run value is `0`, which creates a baseline without sending old enrollment notifications.
5. Review everything before Azure or tenant changes begin.

Rerunning `azd up` reuses and rechecks saved choices. No Node.js installation or npm package restore is performed on the administrator workstation or in Azure.

Pin the published `v1.0.0` tag to use that snapshot for a review or test deployment.

```powershell
azd init --template nathanmcnulty/azd-device-notifications --branch v1.0.0
```

Use the template for `v1.0.0` review and test deployments. The separately downloadable `azd-device-notifications-function-v1.0.0.zip` can extract unreadable files on Linux. The template builds a readable ZIP from its checked-in Function files. See [v1.0.0 template and Function ZIP](docs/deployment.md#v100-template-and-function-zip) for the exact revision and initialization steps.

## Finish setup and prove delivery

Complete only the destinations you selected:

1. **Personal Teams messages:** use one proof recipient per azd environment and run `./scripts/Install-TeamsPersonalApp.ps1 -AdminUpn <teams-admin@contoso.com> -UserId <entra-user-object-id>`. The guarded helper publishes or updates the generated package and installs it for that exact recipient in personal scope. Availability remains governed by the tenant's Teams app policy; review it in Teams admin center. Do not add the app to a Team or channel.
2. **Teams Workflow:** confirm the Workflow has a durable co-owner, then verify both a successful run and the message in the intended channel or chat.
3. **Email:** `azd up` configures mailbox-limited Exchange access. If the step was interrupted or the mailbox changes, follow [Deployment](docs/deployment.md#6-configure-shared-mailbox-email).

While collection is still paused, run:

```powershell
./scripts/Test-Deployment.ps1
./scripts/Test-Deployment.ps1 -TestDelivery
```

The second command sends `[TEST]` notifications through the real delivery code. Confirm that every expected Teams card and email arrives. An HTTP success alone is not proof that a person received the message.

`Test-Deployment.ps1` writes a schema-validated, secret-redacted report to
`reports/deployment-validation.json`. Use `-Plan` to inspect the checks without
authentication, cloud requests, endpoint probes, or delivery.

When every selected path works, enable collection:

```powershell
./scripts/Enable-NotificationCollection.ps1
```

Finally, generate approved real registration, enrollment, and compliance events for the test scope. Synthetic tests prove delivery; real events prove Graph polling and detection.

## What is deployed

```mermaid
flowchart LR
    Entra[Entra device audits] --> Function[Azure Function]
    Intune[Intune managed devices] --> Function
    Function --> Tables[Tables: checkpoints and history]
    Tables --> Queue[Notification queue]
    Queue --> TeamsUser[Owner Teams message]
    Queue --> TeamsAdmin[Admin Teams Workflow]
    Queue --> Mail[Shared-mailbox email]
```

The Azure Function polls supported Microsoft Graph v1.0 endpoints. Azure Tables keep checkpoints, device snapshots, fingerprints, Teams conversation references, and delivery history. Azure Queue Storage separates detection from delivery. Application Insights and Log Analytics provide operational evidence.

Azure resources can incur charges. Review the selected region, polling scope, and retention needs before production use. See [Architecture and boundaries](docs/architecture.md) for retry and security details.

## Common choices

- Start with a dedicated test group instead of all users.
- Keep the enrollment lookback at `0` for the first run.
- Configure at least one administrator route.
- Do not enable a route until its destination is ready.
- Keep Teams Workflow callback URLs private; treat them like passwords.
- Export records your organization must retain before cleanup.

Advanced settings—including per-event routes, schedules, exclusions, privileged users, and quiet hours—are documented in [Configuration](docs/configuration.md).

## Documentation

| Guide | Use it for |
|---|---|
| [Deployment](docs/deployment.md) | Detailed Teams and Exchange setup |
| [Identity and permissions](docs/identity-and-permissions.md) | Administrator roles and runtime access |
| [Configuration](docs/configuration.md) | Scope, routes, schedules, and exclusions |
| [Operations](docs/operations.md) | Tests, monitoring, troubleshooting, and teardown |
| [Privacy and retention](docs/privacy.md) | Stored data, credentials, retention, and purge limits |
| [Architecture](docs/architecture.md) | Polling, delivery, retries, and security boundaries |
| [Notification contracts](docs/notification-contracts.md) | Versioned event mappings, safe route results, and upgrade sequencing |

## Cleanup

Export any history that must be retained, then run:

```powershell
azd down --purge --force
```

The predown hook removes and verifies absence of solution-created Teams catalog/install objects and Exchange objects recorded by this environment. It preserves adopted tenant objects and administrator-owned Workflows. Follow the [teardown checklist](docs/operations.md#teardown).

## For contributors

Use Node.js 26 LTS to test and rebuild the committed runtime. Run `nvm install` at the repository root or install the latest 26.x patch. CI selects 26.x. The local build and packaging tests used Node.js 26.15.1. Administrators deploying with `azd` do not need Node.js or npm.

The existing Linux Flex Consumption (FC1) app requests Node.js 26 through `functionAppConfig`. Azure manages the patch version. Check [Azure Functions language support](https://learn.microsoft.com/azure/azure-functions/supported-languages) and runtime availability in the target region before deployment. Offline package tests do not establish the deployed version or verify notification delivery.

Local verification was run with PowerShell 7.6.6. The offline repository validator requires Pester 6.2.0 and Bicep 0.46.1, and imports Microsoft.Graph.Authentication 2.42.0 to verify the administrator helper's exact module selection. The selected versions and Graph package hash are recorded in [`toolchain.lock.json`](toolchain.lock.json).

```powershell
Install-Module PSScriptAnalyzer -RequiredVersion 1.24.0 -Scope CurrentUser
Install-Module Pester -RequiredVersion 6.2.0 -Scope CurrentUser
Install-Module Microsoft.Graph.Authentication -RequiredVersion 2.42.0 -Scope CurrentUser
az bicep install --version v0.46.1
./scripts/Test-Repository.ps1
```

```powershell
Set-Location ./src
npm ci
npm test
npm run typecheck
npm run build
npm run bundle
```

Continuous integration rebuilds `function-package/index.cjs` and rejects a change when the committed runtime does not exactly match the reviewed source. GitHub marks that reproducibly generated bundle as generated; Git whitespace checks are disabled only for this upstream-generated artifact and remain enforced for all handwritten files.

Push a new protected annotated version tag on the current default-branch commit
to build, verify, and publish the deterministic release assets. Use manual
dispatch on the default branch to preview artifacts. A protected stable tag
matching `metadata.template` in `azure.yaml` also publishes an attested
`azd-solution-update.json` with the existing assets. See
[local upgrades](docs/deployment.md#local-source-upgrades).
`.release/readiness.json`
records the required personal Teams installation and recipient-visible delivery
proof. Tenant setup and app installation remain administrator-owned.

Report vulnerabilities privately as described in [SECURITY.md](SECURITY.md). Do not put Workflow callback URLs, tenant identifiers, user or device details, or notification content in public issues.
