# Deployment

Deployment is intentionally phased. The first `azd up` creates and validates the Azure foundation with collection paused. Finish and prove the selected destinations before enabling Graph polling.

## 1. Prepare the administrator session

Install Azure CLI, Azure Developer CLI 1.23 or later, and PowerShell 7.6 or later. Provisioning uses Bicep CLI 0.46.1; install and verify it with `az bicep install --version v0.46.1` and `az bicep version`. `azd` selects its own Bicep compiler, so before an `azd` command that compiles infrastructure, set `AZD_BICEP_TOOL_PATH` in the current PowerShell process to the absolute path of the selected Bicep 0.46.1 binary and verify that binary's version:

```powershell
$env:AZD_BICEP_TOOL_PATH = '<absolute-path-to-bicep-0.46.1>'
& $env:AZD_BICEP_TOOL_PATH --version
```

Email setup additionally requires the ExchangeOnlineManagement PowerShell module. Personal Teams app management requires Microsoft.Graph.Authentication 2.42.0; install the exact version with `Install-Module Microsoft.Graph.Authentication -RequiredVersion 2.42.0 -Scope CurrentUser`. Administrators do not install Node.js or npm: the repository contains the ready-to-run Function package, including its application dependencies, and deployment performs no local or remote npm restore or source build.

If an administrator Teams Workflow route will be selected, create **Post to a chat or channel when a webhook request is received** now, choose the intended destination, add a durable co-owner, and copy the callback URL. The first-run wizard requires and validates that credential before it enables the route.

Use an account with the roles listed in [identity and permissions](identity-and-permissions.md). Confirm that the Azure CLI is signed in to the intended tenant and subscription through its normal broker or browser flow:

```powershell
az account show --query '{tenant:tenantId,subscription:id,name:name}'
azd auth login
```

Do not use device-code authentication. The preprovision guard stops when the active Azure CLI tenant, subscription tenant, and azd tenant do not match.

Use a fresh azd environment name. Preprovision refuses an existing `rg-<environment-name>` unless the same local environment recorded its creation and its exact ownership tags still match; there is no implicit Azure resource-group adoption.

After provisioning, every script that can deploy to, read keys from, test, enable, or pause the Function App refreshes the target from the active azd environment. It requires the exact `rg-<environment-name>` resource group and exact Function App resource ID and ownership tags. A stale terminal value or an app from another environment is rejected before the operation.

## 2. Initialize and review choices

Use the default branch only for review and test deployments.

```powershell
azd init --template nathanmcnulty/azd-device-notifications
azd up
```

The first-run review covers:

- selected users/groups or an explicitly acknowledged all-users scope;
- owner and administrator routes for each event;
- required Teams Workflow, administrator email, and shared-mailbox values;
- an enrollment lookback, where `0` is the recommended baseline-only first run;
- a final summary before tenant or Azure changes.

Choices are saved in the azd environment. An interrupted or incomplete onboarding resumes and revalidates those choices. Advanced administrators can configure the same environment values described in [configuration](configuration.md).

Pin the published `v1.0.0` tag to use that snapshot for a review or test deployment.

```powershell
azd init --template nathanmcnulty/azd-device-notifications --branch v1.0.0
```

### v1.0.0 template and Function ZIP

The published release asset `azd-device-notifications-function-v1.0.0.zip` records zero Unix permissions. On Linux, Info-ZIP extracts its six files as mode `0000`, including the required `host.json`. Use the tagged azd template for review and test deployments and avoid using that asset as a deployment input.

For a checkout pinned to the verified tag commit, initialize a fresh local project from that checkout:

```powershell
git clone --branch v1.0.0 --single-branch https://github.com/nathanmcnulty/azd-device-notifications.git
if ($LASTEXITCODE -ne 0) { throw 'Unable to clone the v1.0.0 template.' }
Set-Location ./azd-device-notifications
if ((git rev-parse HEAD) -cne 'deb7732055f619217f6a953c7d0113621cc4edc1') {
    throw 'Unexpected v1.0.0 revision.'
}
azd init --environment my-device-review
```

Choose a fresh environment name. When you later run `azd up` for an authorized review or test deployment, the tag's predeploy hook builds `function-package/device-notifications.zip` from the six checked-in Function files and submits it with remote build disabled. Offline verification on Linux found the same six file contents as the published asset, with regular-file mode `0644` in the hook ZIP. The [release ZIP generator fix](https://github.com/nathanmcnulty/azd-device-notifications/pull/83) applies to newly built release ZIPs from updated source.

## Optional shared workspace for Application Insights

Default deployments keep their own workspace, with the same name, retention,
access settings and Function diagnostic export. Upgrading with both workspace
values unset keeps that default. Give the two solutions distinct azd
environment names so they have separate deployment resource groups.

To link Application Insights to a shared workspace, choose an existing
workspace in the same subscription and Azure region. Its resource group
must be independently managed and outside every azd deployment group.
After initializing and selecting the azd environment, list candidates,
preview the exact ID, then save it only after review:

```powershell
./scripts/Select-SharedWorkspace.ps1 -Environment 'my-environment'
$workspace = '<full workspace resource ID>'
./scripts/Select-SharedWorkspace.ps1 -Environment 'my-environment' -ResourceId $workspace
./scripts/Select-SharedWorkspace.ps1 -Environment 'my-environment' -ResourceId $workspace -Apply
```

`-Apply` saves `AZD_MONITOR_WORKSPACE_RESOURCE_ID` and
`AZD_MONITOR_WORKSPACE_LOCATION` to the selected local azd environment.
Provisioning verifies the saved values, then links only this solution's
Application Insights component. A new shared-mode installation skips the
separate Function diagnostic export and workspace creation. The workspace
owner retains control of settings, access and deletion. Review the deployer's
access to read and link the workspace, and the readers who can query its
telemetry. Workspace-level access can expose data from multiple solutions.

Sharing consolidates telemetry storage. Ingestion, retention, queries and
any enabled exports still drive cost. Check expected data, residency,
retention and billing with the workspace owner before using it. Delivery
state and queue storage stay with each solution.

Switching an existing installation changes where new Insights telemetry
lands. Historical data stays where it was collected. Incremental provisioning
leaves the old solution-owned workspace and its direct diagnostic export in
place. Review both separately if you deliberately switch. To return to the
standalone default, clear both values together and review the next
provisioning run. Remove each solution separately and keep the shared
workspace outside its deletion scope.

## 3. Confirm foundation readiness

The initial deployment uploads the reviewed Function package already contained in the repository, with remote build disabled. It should report the Function App state and exact core Graph application-role assignments. When personal Teams messages are selected, it also creates `teams-app/device-notifications.zip`.

On current `main`, after Azure accepts the upload, the deployment hook saves the submitted ZIP's SHA-256, exact Function resource ID, and upload completion time under `reports/deployment-submissions/`. Use this local receipt when azd suppresses hook output. For an independent byte comparison, first verify the exact subscription, tenant, Function App, deployment identity, and blob container in the app's Flex Consumption deployment settings. Use an operator's existing blob data read permission on that container. Read the package blob's ETag and download the blob with Azure CLI `--auth-mode login` and `--if-match` set to that ETag. Then compare its SHA-256 with the submission record. Azure resource management access and the app's managed identity permissions are separate from the operator's blob data access. [Azure Blob data permissions](https://learn.microsoft.com/en-us/azure/storage/blobs/assign-azure-role-data-access)

Record the blob match separately from the deployment's activation evidence. Use the [Flex Consumption Deployment diagnostic](https://learn.microsoft.com/en-us/azure/azure-functions/flex-consumption-plan) on the same app to correlate the package with deployment history and package status.

When upgrading an existing environment to a version that includes notification contracts, run `azd provision` before any code-only `azd deploy notifier`. Provisioning adds the environment metadata required for schema-valid delivery results; deploying the Function first causes startup to fail closed. See [Notification contracts](notification-contracts.md#provision-before-a-code-only-deployment).

At this point `DEVICE_NOTIFICATION_COLLECTION_ENABLED` remains `false`. This is expected: a running Function App and assigned Graph permissions prove infrastructure readiness, not message delivery. Finish every selected destination below.

## 4. Verify a Teams Workflow

Use these steps only when an administrator `teamsWebhook` route is selected:

1. Confirm the callback entered during the wizard still belongs to the intended chat or standard/shared channel. Check current Microsoft support before using a private channel.
2. Confirm the Workflow uses a durable organizational connection and has at least one co-owner.
3. If the callback must be changed, treat it as a credential and update the environment before reprovisioning:

   ```powershell
   azd env set TEAMS_ADMIN_WEBHOOK_URL '<callback-url>'
   azd provision
   ```

4. Submit the harmless validation payload described in [operations](operations.md#validate-every-selected-delivery-path).
5. Confirm both `Succeeded` in the Workflow run history and the expected card in the intended destination.

Legacy Office 365 connectors are not used. The callback URL is held in the local ignored azd environment and in Function App configuration; anyone who can read either location can replay it.

## 5. Configure Teams personal messages

Use these steps only when a `teamsDm` route is selected:

1. Run the repository lifecycle helper for the intended proof recipient:

   ```powershell
   ./scripts/Install-TeamsPersonalApp.ps1 `
       -AdminUpn teams-admin@contoso.com `
       -UserId <entra-user-object-id>
   ```

   Use one proof recipient per azd environment; the ownership receipts intentionally bind cleanup to one exact installation. The helper validates the package against the deployed tenant, workload identity, Function host, and personal notification-only scope. It publishes or updates the organization catalog app and installs it for the exact recipient object ID using delegated `AppCatalog.ReadWrite.All` and `TeamsAppInstallation.ReadWriteForUser`. Normal broker/browser sign-in is used when the cached administrator session needs consent.
2. If an exact matching catalog app or personal installation exists without this azd environment's creation receipt, the helper stops. Verify its provenance before explicitly rerunning with `-AdoptExisting`; adopted objects are preserved during teardown. A higher package version updates a solution-created catalog automatically. Updating an adopted catalog additionally requires `-UpdateExisting` so that shared tenant content is never changed implicitly.
3. Review the resulting app and its availability in **Teams apps > Manage apps**. Availability is tenant-policy state: use app-centric user/group assignment where supported, or a narrowly assigned administrator-owned app permission/setup policy. The helper retries normal policy propagation but does not rewrite tenant-wide app policy.
4. Do not use **Add to team**. This package declares only the `personal` bot scope so that device-owner notifications are delivered privately. The separate Azure Bot `MsTeamsChannel` resource is enabled automatically during provisioning and is not a Team or channel installation.
5. Wait for availability/install propagation and confirm the installation activity reaches the bot. That activity supplies the conversation reference required for proactive delivery.
6. Run the personal-message validation in [operations](operations.md#validate-every-selected-delivery-path) for every test recipient.

Do not grant the workload broad Teams app-installation permission. Publication, availability, and installation are administrator deployment actions; the runtime managed identity retains only its device and audit-log read permissions. Administrator-owned groups or app setup policies can scale installation after the test group succeeds.

## 6. Configure shared-mailbox email

Use these steps only when an `email` route is selected. Do not grant the managed identity the Entra `Mail.Send` application role, which would permit sending as every mailbox.

During interactive `azd up`, postprovision connects through the normal Exchange Online browser flow and configures mailbox-scoped Application RBAC automatically. If that step was interrupted or the sender mailbox changes, repair it with:

```powershell
./scripts/Configure-ExchangeMail.ps1 `
    -SenderMailbox notifications@contoso.com `
    -AdminUpn exchange-admin@contoso.com
azd provision
```

The script disconnects other Exchange sessions, opens one connection for the exact administrator UPN, and verifies that connection's tenant and user before mutation. It creates an Exchange service-principal pointer, a recipient scope that resolves only to the requested mailbox, and an `Application Mail.Send` management-role assignment. Exact target intent and per-object `create-pending` checkpoints are recorded before mutation so an interrupted setup remains cleanable.

If exact matching objects already exist but have no creation receipt in this azd environment, setup stops. After independently verifying their provenance and exact app, principal, scope, role, and mailbox binding, explicitly opt in with `-AdoptExisting`. Adopted objects are recorded but never removed by automated teardown.

Before continuing:

1. Confirm `Test-ServicePrincipalAuthorization` reports `Application Mail.Send` with `InScope` equal to `True` for the selected mailbox.
2. Confirm the same identity is not in scope for an unrelated mailbox.
3. Send a harmless test and confirm final receipt. A Graph `202 Accepted` response proves only that Exchange accepted the request for processing.

## 7. Validate and enable collection

Follow [validate every selected delivery path](operations.md#validate-every-selected-delivery-path). Do not mark setup complete based only on resource state or an HTTP acceptance response.

With collection still paused, rerun infrastructure/configuration validation and send all three protected synthetic event types through the normal dispatch path:

```powershell
./scripts/Test-Deployment.ps1
./scripts/Test-Deployment.ps1 -TestDelivery
```

Owner routes prompt for a prepared test user's object ID, UPN, and email address. Confirm every expected `[TEST]` Teams card and email reaches its intended recipient. A complete run records a fingerprint of the exact routes and destinations.

Then start the interactive enablement review:

```powershell
./scripts/Enable-NotificationCollection.ps1
```

The enablement script revalidates configuration, tenant context, and the proof fingerprint, then requires exact confirmation of the saved scope and enrollment backfill before it changes the Function App setting. It sets onboarding to `enabled-awaiting-live-event-validation`.

Finally, induce one approved Graph-backed test event of each enabled type and confirm detection, queueing, delivery, and history independently. Synthetic tests prove dispatch only; they do not prove Graph polling, timer execution, normalization, or ingestion delay.

## Local source upgrades

Use this workflow for projects initialized from the tagged repository or
from its source archive. The Function ZIP is a runtime artifact. Keep the
current project's `.azure/` and ownership state in place.

Check out the exact target release in a separate trusted Git directory
containing both tags. From your initialized project root, run its updater:

```powershell
../reviewed-device-notifications/scripts/Update-Solution.ps1 -Source ../reviewed-device-notifications -From v1.0.0 -To v1.1.0
```

The template declares `1.1.0` for the next release. Use the example target once
that tag is published. The helper accepts the original `v1.0.0` source
even though that release's `azure.yaml` declares
`0.1.0`. It requires the original tagged commit and an unmodified manifest.
Resolve conflicts, preview again, and repeat with `-Apply` when ready.
Review configuration, permissions, release notes, and recipient-route proof
before deploying separately. The local patch preserves environment and report
files and runs no deployment hooks.

## Licensing and service ownership

- An active Intune subscription is required; managed users and devices need licensing appropriate to their management scenario.
- Teams recipients need Teams enabled and organizational policy must permit the custom app. Power Platform ownership and request limits apply to Workflows.
- The sender must be a usable Exchange Online shared mailbox. Applicable mailbox licensing, storage, and feature limits still apply.
- Entra audit-log availability and retention depend on the tenant license. Export logs through an approved organizational process when longer retention is required.

Treat these as predeployment checks rather than permanent product guarantees; verify current Microsoft licensing and channel support for the target tenant.
