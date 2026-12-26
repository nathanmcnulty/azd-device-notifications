# Architecture and boundaries

```mermaid
flowchart LR
    Entra[Entra device audits] --> Detect[Detect and normalize]
    Intune[Intune managed devices] --> Detect
    Detect --> State[Tables: checkpoints and history]
    State --> Queue[Notification queue]
    Queue --> Owner[Owner: personal Teams bot or email]
    Queue --> Admin[Admins: Teams Workflow or email]
```

The ready-to-run Node.js Function is committed in `function-package`; administrators do not build it or restore npm packages. The TypeScript source remains in `src`, and continuous integration proves that the committed bundle matches that source. Bot Service is deployed only when a personal Teams owner route is selected.

## Collection and readiness

Collection is disabled by default. The first deployment creates the Azure foundation and assigns runtime permissions, but polling does not begin until administrators configure destination prerequisites and prove every selected route through a protected synthetic endpoint. The endpoint is function-key protected, works only while collection is paused, and invokes the normal dispatch path. A fingerprint binds proof to the exact routing and destination configuration; changing it invalidates enablement proof.

Synthetic tests prove the delivery path, not Microsoft Graph polling, audit ingestion, device normalization, or timer execution. After collection is enabled, administrators must still perform approved real registration, enrollment, and compliance drills.

The Entra timer queries `GET /auditLogs/directoryAudits` every five minutes with a configurable overlap. It accepts successful `Register device` and `Add device` operations, finds device and user targets by type or properties rather than array position, and fingerprints the immutable audit ID.

The Intune timer queries `GET /deviceManagement/managedDevices` every 15 minutes. The first observation establishes a compliance baseline. The recommended zero-hour enrollment lookback suppresses enrollment backfill. An administrator can explicitly select a positive, bounded lookback so a recent `enrolledDateTime` produces an enrollment notification. Later compliance state differences produce transition events without collapsing `unknown`, `error`, and `inGracePeriod` into a boolean.

Registration actor, explicit owner, Entra device ID, and Intune managed-device ID remain distinct. When an audit has no explicit owner, the registering user is the end-user recipient while remaining identified as the actor. Registration and enrollment are separate lifecycle facts even when they correlate to the same Entra device ID.

## State and retries

```mermaid
flowchart TD
    Found[Event found] --> Reserve{New fingerprint?}
    Reserve -- No --> Skip[Skip duplicate]
    Reserve -- Yes --> Queue[Place on queue]
    Queue --> Deliver[Try every selected route]
    Deliver --> Record[Record successful routes]
    Deliver --> Retry{Temporary failure?}
    Retry -- Yes --> Queue
    Retry -- After 5 attempts --> Poison[Poison queue for investigation]
```

- `DeviceNotificationState` stores watermarks, snapshots, and Teams conversation references.
- `DeviceEventFingerprints` reserves normalized events before queueing and suppresses overlapping audit polls.
- `DeviceNotificationHistory` records each event, audience, and transport delivery.
- `device-notifications` is the outbox. Azure Functions retries failed deliveries five times before moving them to the standard poison queue.

One route failure does not prevent attempts to other routes. Successful routes are recorded and skipped on queue retry. Stale pending event reservations are recovered after 15 minutes so a Function termination cannot permanently suppress an event. A delivery reservation can be reclaimed after two minutes only before its provider send starts. The dispatcher durably marks the send boundary first; any failure or termination after that mark leaves the route for operator review rather than automatically sending it again. This favors avoiding duplicate messages over automatic recovery of uncertain sends, including a crash just before the provider call.

Each evaluated route also emits a versioned, administrator-safe delivery result. Canonical keys include the tenant, namespaced event type, stable event ID, and logical route ID. A read-only legacy-key fallback recognizes delivered rows and preserves older pending rows for review after their two-minute lease expires. The two row keys cannot provide a transactional cutover while old and new workers run concurrently; drain old workers before upgrading. See [Notification contracts](notification-contracts.md).

An unavailable route is different from a retryable failure. For example, a missing Teams personal conversation or a route with no configured destination cannot prove delivery and may be consumed without retry. The readiness gate exists to prevent collection until these prerequisites have been tested. Administrators must monitor warnings and delivery history rather than treating queue completion as message receipt.

## Delivery

Teams personal messages use an Azure Bot with a user-assigned managed identity. The Teams app must be installed for the user; its installation activity supplies the supported conversation reference used for proactive messages. The service does not misuse Graph migration permissions or delegated user tokens.

Both HTTP routes accept JSON objects up to 256 KiB. The streaming reader counts actual bytes before JSON parsing, including when Content-Length is absent or understated; oversized bodies return 413 and malformed JSON returns 400. The Azure host has the same 262144-byte limit through `FUNCTIONS_REQUEST_BODY_SIZE_LIMIT`. On `/api/messages`, the native Teams SDK validates service tokens before conversation storage. The source candidate removes the affected BotBuilder/Zod package chain. Dependency checks cannot establish live Teams authentication or recipient delivery. See [Azure Functions HTTP streaming](https://learn.microsoft.com/azure/azure-functions/node-http-stream) for the streaming and host-limit settings.

Conversation capture additionally requires the configured tenant, `msteams` channel, personal conversation and valid owner object ID. Conflicting conversation tenant IDs and group flags are rejected. Valid references retain the normalized tenant and owner in the SDK's standard `conversation.tenantId` and `user.aadObjectId` fields. Proactive sends require those same scope fields to match the requested recipient.

Only an authenticated personal `installationUpdate` with action `add` and a valid UTC activity timestamp can register a route. Messages, upgrades and callbacks without ordering evidence cannot register or replace it. A new add must be strictly later than the latest observed installation event for that owner and tenant. Redelivery of the active add is idempotent. If a distinct conversation has an add at the same instant as the active add, the handler discards the routing reference and keeps the latest event time. Neither arrival order can restore the route by replay. Only a strictly newer scoped add can establish it again. This protection starts when the conflict is observed and cannot recall an earlier send. A matching `remove` at or after the active add clears the route, including on a timestamp tie. A remove for another conversation can advance the time used to reject delayed adds but cannot remove the current conversation. The handler records removals even when they arrive before an add. It uses conditional creates and ETag replacements in a single owner row. A write conflict requires reading the row and checking the event again.

An older unversioned reference cannot support delivery. A new authenticated installation can replace it only when its owner and tenant are known and the add is later than the table write time. Leave incomplete or ambiguous rows for approved operator review. Keep collection paused until the exact installation, signed callback, visible delivery and reversible removal are verified. No automatic reinstallation occurs.

The Azure Bot `MsTeamsChannel` resource is the transport connection between Bot Service and Microsoft Teams. It is not a Teams team or channel. The app package intentionally declares only `personal` scope, so administrators publish it to the organization app catalog and install it for individual recipients rather than adding it to a Team or channel.

Admin Teams delivery uses a Power Automate Workflows webhook bound to a configured channel or chat. Workflow ownership and its callback URL must be managed as credentials. The URL is present in the local azd environment and Function App configuration. Email uses Graph `sendMail` from one shared mailbox, authorized by Exchange Application RBAC rather than tenant-wide Entra `Mail.Send`.

## Destructive-action boundary

No runtime path writes device state or compliance policy. Administrative links are created only from validated identifiers and open Microsoft admin experiences where the signed-in administrator's normal authorization applies. The only tenant writes performed during setup are exact managed-identity Graph role assignments and optional ownership-recorded Exchange Application RBAC objects.

## Current scope

This release completes the three requested end-to-end scenarios. Grace-deadline reminders, stale/duplicate/ownership/enrollment-failure events, ticket/remediation webhooks, acknowledgement workflows, and optional Defender or certificate enrichment are intentionally later phases. None requires a destructive device action.
