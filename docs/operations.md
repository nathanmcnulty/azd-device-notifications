# Operations

## Repository validation

Run `./scripts/Test-Repository.ps1` before proposing deployment changes. Its
PowerShell gate requires a nonempty suite in which every discovered test passes.
Skipped or inconclusive tests, discovery failures, and other incomplete execution
stop validation before dependency installation or Node build commands. The
production dependency audit remains a separate required gate; passing source
tests does not establish native delivery or deployment acceptance.

## Teams request authentication

`POST /api/messages` uses native Teams SDK service-token validation with unauthenticated requests disabled. The bot app ID comes from the user-assigned managed identity client ID output, paired with the configured Entra tenant. Conversation storage is touched only after the SDK callback and tenant, personal-conversation, and owner checks succeed. The local unsigned-request rejection verifies the authentication boundary only; it is not live tenant or recipient-delivery evidence.

## Deployment states

Use these checkpoints when handing the solution to another administrator:

1. **Foundation ready:** Azure resources are running and required Graph roles are assigned.
2. **Delivery validation required:** Teams and Exchange onboarding is incomplete or lacks proof. Collection remains disabled.
3. **Delivery tested:** all three protected synthetic event types passed every selected route and the exact configuration fingerprint was recorded. Collection remains disabled.
4. **Collection enabled, live validation required:** collection is enabled and real Graph-backed event drills remain outstanding.
5. **End-to-end validated:** an approved event of each enabled type was detected, queued, delivered, and recorded.

Do not describe the deployment as operational at checkpoint 1.

## Validate every selected delivery path

Record the date, test identity, audience, transport, expected destination, actual result, and related Workflow/Function evidence for every enabled route.

Keep collection paused and run all three event types through the deployed Function's protected synthetic endpoint:

```powershell
./scripts/Test-Deployment.ps1
./scripts/Test-Deployment.ps1 -TestDelivery
```

When owner routes are enabled, provide a prepared test user's Entra object ID, UPN, and email address at the prompts. The user must be directly selected, belong to a selected monitored group, or be covered by the explicitly confirmed all-users scope. You can also provide the values explicitly:

```powershell
./scripts/Test-Deployment.ps1 -TestDelivery `
    -TestUserId <entra-user-object-id> `
    -TestUserUpn test-user@contoso.com `
    -TestUserEmail test-user@contoso.com
```

The script obtains a Function host key without printing it, calls only the test endpoint, and clears the key reference afterward. The endpoint refuses testing when either the azd environment or live Function setting says collection is enabled. Messages are labeled `[TEST]` and use the normal route dispatcher and delivery-history path.

Every run writes `reports/deployment-validation.json` using the shared portfolio
validation contract. The report is redacted and ignored by Git. Run
`./scripts/Test-Deployment.ps1 -Plan` to inspect the exact check set without
authentication, Azure or Graph reads, the unauthenticated endpoint probe, or
synthetic delivery.

The validation engine is vendored from reviewed Reference commit
`bb4d9a26a093d6ee16b3b19f73619a70aecb3592` as deployment-validation 2.0.0.
It requires PowerShell 7.6 or newer. The lock records every file hash; validation
does not fetch code from Reference at runtime. This adoption changes the module
version and runtime floor only; the engine implementation and report schema are
unchanged. Source adoption does not establish native delivery qualification.

A complete default run tests `deviceRegistered`, `deviceEnrolled`, and `deviceNoncompliant`, then records `DEVICE_NOTIFICATION_DELIVERY_TESTED=true` plus a SHA-256 fingerprint of the exact routing and destinations. Testing only selected `-EventType` values is useful for diagnosis but does not record enablement proof.

### Matching one synthetic Teams card

The paused synthetic endpoint generates one opaque marker for a single Teams attempt. The corresponding personal or Workflow card carries one **Test marker** fact. Mixed routes and email receive no marker. The Function keeps it out of queues, history and application logs.

For an independently authorized trial, keep collection paused in both azd and the Function App. Use the existing `scripts/Test-NotificationDelivery.ps1` inputs for the prepared recipient. Select exactly one `-EventType` with only `user/teamsDm` or only `admin/teamsWebhook` configured. Add `-CorrelationReceiptPath` with a fresh absolute local `.json` path in an existing owner-only directory outside source control. On Unix use directory mode `0700`. On Windows use a fixed local drive with access restricted to the current user. Avoid links, shared or synced folders and transcripts. The wrapper reserves the file before requesting delivery and refuses to overwrite an existing path. Omit this parameter to keep the usual summary without a receipt.

Receipt mode uses only the Function-key-protected `POST /api/test-notification-delivery/receipt-v1` endpoint. The wrapper binds the expected audience and transport in `expectedRoute`. The receipt endpoint rejects duplicate JSON member names within any object, including equivalent escaped names, with HTTP 400 before reserving delivery. The Function checks the effective selection after routing and quiet hours, before reserving delivery. It must match exactly one requested Teams route. An empty selection, an extra destination or a swapped route prevents all delivery attempts. The request cannot select a subset or override routing.

Use the matching wrapper and Function package together. Older deployments lack this endpoint. If it is unavailable or rejects the binding, stop and review the deployment and routing privately. There is no fallback to the standard endpoint. The ordinary validation and collection proof flow continues to use the original endpoint.

The private JSON contains only `eventType`, `audience`, `transport`, `routeStatus`, `providerAcknowledgement`, `recipientReceipt` and `marker`. It contains no recipient identifiers, request body or provider diagnostics. A single-event receipt never records collection enablement proof.

- HTTP 200 with a consistent `delivered` route records `acknowledged`. The transport returned successfully. Human receipt remains `unverified`.
- HTTP 502 with a consistent `reviewRequired` route saves the marker privately and **fails the command**. Acknowledgement may be `unconfirmed` or `acknowledged` if history completion failed after transport returned. Keep the evidence for review. A marker alone cannot establish that a card was sent.
- On timeout, missing or ambiguous evidence, or a file error, treat the outcome as unresolved. Never rely on an empty or partial file. **Do not resend to resolve uncertainty.** Each invocation can create another event and marker.

Compare the saved marker privately with exactly one independently observed card at the intended destination. A Workflow capture alone establishes only machine observation. Record the approved participant’s observation separately. Missing, duplicate or conflicting observations require review. Keep markers and raw receipts out of tickets, logs, environment variables and shared reports. Retain the private file only under the approved evidence policy.

### Teams Workflow

Confirm every synthetic administrator event has a `Succeeded` Workflow run and a `[TEST]` card in the intended channel/chat. Function or Workflow HTTP success alone is insufficient.

### Teams personal message

The [Graph personal install API](https://learn.microsoft.com/en-us/graph/api/userteamwork-post-installedapps?view=graph-rest-1.0) documents an empty HTTP 201 response. It does not promise a `Location` header. The installer verifies one installation, the exact recipient, catalog app, workload and requested version through inventory and direct readback. If the response supplies no `Location`, verification can succeed with a warning while ownership stays `create-pending`. A new `created` receipt requires a single scoped `Location` that agrees with the installation ID and all other identity evidence. A conflict or incomplete readback stops the run.

After a lost response or unresolved create, keep the original azd environment and package. Empty inventory can reflect propagation delay. A pending rerun cannot resubmit, upgrade or authorize cleanup. Have the administrator independently reconcile the original request and verify the exact tenant, recipient, app, installation ID and version. Only then may they rerun the installer with the original inputs and `-AdoptExisting` to record a verified existing installation as `adopted`. Cleanup preserves it. If the installation is absent or evidence still conflicts, leave the receipts intact for administrator review. Never clear a pending receipt to retry or mark it `created` by hand.

For the prepared test recipient:

1. Confirm the approved app is installed in personal scope.
2. Confirm the bot received the installation activity and stored a conversation reference for that Entra object ID.
3. Run the synthetic test with that user's exact object ID, UPN, and email.
4. Confirm all expected `[TEST]` cards arrive in that user's personal chat and matching successful deliveries appear in `DeviceNotificationHistory`.

Installing the app is not delivery proof. A missing conversation reference makes the synthetic proof fail; correct the installation and rerun the complete test before enablement. After collection begins, an unavailable personal route may not be retried, which is why pre-enable proof is required.

### Shared-mailbox email

1. Run `Test-ServicePrincipalAuthorization` for the configured sender and confirm `Application Mail.Send` is `InScope=True`.
2. Test an unrelated mailbox and confirm it is not in scope.
3. Run the synthetic test for every configured owner/admin email audience.
4. Confirm final receipt of every expected `[TEST]` message, sender identity, intended recipients, and corresponding successful delivery-history records.

Graph `202 Accepted` is not final-delivery proof. Check Exchange message trace when acceptance succeeds but the message does not arrive.

## Review paused-host telemetry offline

Use already-exported evidence from the same verified Function App and observation window. Project `AppTraces` records to `Message` and `AppRequests` records to `Name` and `OperationName`. Save the projected arrays as `traces` and `requests` in one JSON object. Keep the capture scope and original timestamps with the evidence. The [synthetic fixture](../tests/fixtures/paused-notification-telemetry.json) shows the input shape.

```powershell
./scripts/Test-NotificationTelemetry.ps1 -TelemetryPath ./capture.json -DeploymentReportPath ./reports/deployment-validation.json | ConvertTo-Json -Depth 5
```

The script reads local files and reports counts. Ordinary function-name mentions and poll timer starts are separate from dispatch or synthetic invocation records. A logged result must pass the [embedded delivery-result schema](../contracts/notifications/notification-delivery-result.schema.json) to count as activity. A valid result with status `skipped` still counts. A paused deployment report records the separate decision to skip the synthetic check.

`no-activity-observed` requires usable records from both sources and a verify-mode deployment report showing paused collection and a skipped synthetic check. Missing sources, malformed rows or invalid result markers give `incomplete` unless positive activity was observed. Invalid JSON or duplicate members in either input file stop the check. The counts describe the supplied capture only. Confirm recipient delivery and collection enablement separately.

## End-to-end test tenant validation

Start with `DEVICE_NOTIFICATION_SCOPE_MODE=selected` and dedicated test identities or a test group.

1. Complete synthetic proof for every selected path and inspect the actual Teams/email results.
2. Run `./scripts/Enable-NotificationCollection.ps1` and approve its exact scope and backfill review.
3. Register a test device and wait through the five-minute Entra polling interval plus ingestion delay.
4. Enroll a new Intune test device. A baseline-only deployment uses a zero-hour lookback; test enrollment detection with a deliberate positive lookback only in a bounded test scope.
5. Apply an approved test compliance policy that moves the device from its recorded baseline to an alerting state.
6. Confirm owner and administrator routes independently for each real event; synthetic success does not prove these Graph-backed paths.
7. Review Function logs and the following tables in the storage account:
   - `DeviceNotificationState` for watermarks, snapshots, and Teams conversations;
   - `DeviceEventFingerprints` for normalized event reservations;
   - `DeviceNotificationHistory` for successful audience/transport deliveries.
8. Confirm no unexpected message exists in `device-notifications-poison`.

Expected behavior:

- the first compliance observation establishes state without compliance-transition noise;
- a zero-hour enrollment lookback suppresses enrollment backfill;
- replayed or delayed audits are deduplicated by immutable audit ID;
- missing owners skip owner routes but do not inherently prevent administrator routes;
- monitored-group filtering suppresses an event when membership cannot be established;
- `unknown`, `error`, and `inGracePeriod` remain distinct compliance states.

## Troubleshooting

### Setup or Graph assignment returns 403

Azure Owner does not grant Microsoft Graph authority. Confirm the selected tenant, activate Privileged Role Administrator, authenticate again through the normal broker/browser flow if required, and rerun `azd up`. Allow for service-principal and app-role propagation before treating an immediate retry as a permanent failure.

### Collection remains disabled

This is expected until scope is explicit, every route has its required destination, and the exact configuration has passed a complete synthetic test. Review:

```powershell
azd env get-value DEVICE_NOTIFICATION_SCOPE_MODE
azd env get-value DEVICE_NOTIFICATION_TENANT_WIDE_CONFIRMED
azd env get-value DEVICE_NOTIFICATION_ONBOARDING_STATUS
azd env get-value DEVICE_NOTIFICATION_DELIVERY_TESTED
azd env get-value DEVICE_NOTIFICATION_COLLECTION_ENABLED
```

Do not force the collection flag merely to clear the status. Correct the readiness issue, run `./scripts/Test-Deployment.ps1` and `./scripts/Test-Deployment.ps1 -TestDelivery`, inspect the delivered messages, and then use `./scripts/Enable-NotificationCollection.ps1`.

`-AllowUntestedDestination` is an explicit last-resort override. It requires an additional warning acknowledgement and accepts that events may be missed. Do not use it to avoid diagnosing a normal setup failure.

### Teams personal delivery says no conversation exists

Confirm the app package belongs to the current azd environment, the app is approved and permitted, and it is installed in **personal** scope for the exact recipient. Check Function logs for the installation activity. Reinstall only after confirming app policy propagation. Events consumed before the conversation existed may need a new approved test event.

### Teams Workflow returns 401, 404, or 410

Confirm the callback belongs to the intended active Workflow and was copied in full. Inspect Workflow ownership, connection authorization, destination access, and run history. If the URL was rotated, update `TEAMS_ADMIN_WEBHOOK_URL`, rerun `azd provision`, and retest. Treat an exposed URL as compromised.

### Email returns `ErrorAccessDenied`

Confirm the Exchange service-principal pointer references the current managed identity, the management scope resolves exclusively to the sender, and the role assignment uses `Application Mail.Send`. Rerun `Test-ServicePrincipalAuthorization`; allow for Exchange propagation and do not compensate by granting tenant-wide Entra `Mail.Send`.

### Group-scoped events are suppressed

Confirm the subject is a user, the configured IDs are Entra group object IDs, and transitive membership is present. Hidden-membership groups require a permission the template intentionally does not grant. Graph checks are batched in groups of 20.

### Timers appear late or duplicate reads occur

Schedules use Azure Functions NCRONTAB semantics and normally run in UTC. The Entra overlap deliberately rereads recent audits to tolerate ingestion delay; fingerprints suppress duplicate events. Check Function timer status and Application Insights before changing schedules.

### Messages enter the poison queue

Inspect the original event and each route's Function error before replay. Correct the destination or permission first. Preserve the poison message as evidence, then use an approved, documented replay procedure; arbitrary reinsertion can create duplicate external messages.

If a delivery result has `AmbiguousDeliveryOutcome` or `OperatorReviewRequired`, inspect the exact `DeviceNotificationHistory` row under partition `notification` and the logged `idempotencyKey`. A `sendStarted` row, or a stale legacy `pending` row, means the provider may have accepted the message. Preserve the poison event and provider/recipient evidence; do not delete that row or replay the event until the exact route's outcome is reconciled. After confirming delivery, record the exact row as `delivered` with its sent time. Only after confirming the provider did not accept the send may an operator remove that exact row using its ETag and replay the saved event. If acceptance cannot be established, retain the row and resolve the message with the intended recipient manually.

## Routine maintenance

- Test every selected route and one end-to-end event on an organizationally approved schedule.
- Review managed-identity Graph permissions and Exchange mailbox scope after configuration changes.
- Review Workflow owner/co-owner status and connection health.
- Confirm the Teams app remains approved and installed for the intended scope.
- Monitor Function failures, queue depth, poison messages, and unexpected growth in state/history tables.
- Review Azure cost and Log Analytics ingestion.
- Export required audit evidence and run the approved data-purge process.

## Release evidence

The manually dispatched **Build release artifacts** workflow runs the complete offline repository validation. Dispatch from the current default branch with the default `publish: false` to build the Function ZIP, `SHA256SUMS`, and SPDX 2.3 SBOM for inspection.

For a future release, select a pre-existing signed annotated version tag as the dispatch ref and supply that exact name as `version`. The tag must point directly to the current default-branch commit. Confirm the authorized signer and the active ruleset that blocks version tag updates and deletions before dispatch. The workflow requires GitHub's protected-ref signal and verification of the signed tag object, then matches the object and commit to the checkout. It adds an archive of that exact commit and verifies provenance for all four assets against the release workflow, tag ref, and commit. Historical `v1.0.0` remains available under its original tag.

With `publish: true`, the existing `release` environment must admit the selected version tag and grant its required reviewer approval. In an environment restricted to protected branches, use selected deployment branches and tags and add the approved version tags as **tag** rules while retaining required reviewers and other controls. After approval, the workflow verifies the downloaded assets and rechecks the original tag object and default-branch revision before publishing.

Stable release generation is fail-closed while `.release/readiness.json` records outstanding evidence. Do not approve a stable release merely because synthetic dispatch succeeded: retain proof that the approved Teams app was installed in personal scope, the bot received its installation activity, and the intended user received the personal `[TEST]` messages. App approval and installation remain explicit administrator-owned prerequisites and are never automated by the release workflow.

## Teardown

Teardown has Azure, Exchange, and Teams ownership boundaries. Export required history before deleting storage.

### 1. Pause collection

```powershell
azd env set DEVICE_NOTIFICATION_COLLECTION_ENABLED false
azd provision
```

Confirm the Function App setting is `false` before tenant cleanup. The pause and cleanup scripts first refresh the active azd target and require the Function App to belong to the exact `rg-<environment-name>` group with matching environment, workload, and service tags.

Wait for active Function executions and queues to settle. Preserve poison messages and history required by policy.

### 2. Remove tenant-side configuration by ownership

- **Exchange:** preview ownership-aware cleanup with `./scripts/Remove-TenantObjects.ps1 -WhatIf`, then run `./scripts/Remove-TenantObjects.ps1`. It removes and verifies absence of exact objects recorded as `created` or `create-pending`, including a partially completed setup where `DEVICE_NOTIFICATION_EXCHANGE_CONFIGURED` was never reached. It preserves `adopted` objects. Do not remove an adopted object without a separate administrator decision.
- **Teams custom app:** preview ownership-aware cleanup with `./scripts/Remove-TenantObjects.ps1 -WhatIf`, then run it normally. Personal removal requires an exact `created` receipt. A conflict or `create-pending` personal intent stops cleanup for review. Use the installer’s `-AdoptExisting` only after independently verifying an existing installation. Cleanup retains removal receipts until the exact owned installation returns HTTP 404 and the scoped inventory is empty. Catalog cleanup still covers `created` and `create-pending` apps. Adopted objects are preserved. Tenant app policies remain administrator-owned and are not rewritten by teardown.
- **Teams Workflow:** an administrator-owned Workflow is never deleted automatically. Disable/delete it or transfer ownership, remove obsolete connections, and rotate/revoke its callback URL.

Retain the azd environment until exact ownership records have been reviewed. Do not infer ownership from a display name alone.

When Exchange setup has any recorded intent, cleanup requires the ExchangeOnlineManagement module. It first closes other Exchange sessions, then reuses the selected Azure CLI account's cached Exchange Online token for the exact recorded tenant; it does not start a separate device-code flow. The connection is explicitly bound to that tenant and administrator UPN and must report exactly one active session matching both. If cached token acquisition, connection, safe cleanup, or post-delete absence verification cannot complete, `azd down` stops without clearing ownership evidence.

### 3. Remove Azure resources

```powershell
azd down --purge --force
```

The predown hook runs the same ownership-aware tenant cleanup before deleting the resource group, including notification state and history. If tenant cleanup cannot prove ownership, teardown stops rather than broadening deletion. The postdown hook then queries the exact subscription and `rg-<environment-name>` target and clears the local Azure resource-group receipt only after Azure reports that group absent; a still-present group fails teardown and preserves the receipt. Confirm the managed identity service principal no longer exists. Finally, remove the local azd environment only after no ownership evidence is needed for tenant cleanup.
