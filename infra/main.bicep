targetScope = 'subscription'

@minLength(1)
param environmentName string
param location string
@description('Optional existing Log Analytics workspace resource ID for Application Insights.')
param existingWorkspaceResourceId string = ''
param tenantId string = tenant().tenantId
param routingConfigBase64 string = ''
param adminEmailRecipients string = ''
param emailSenderUpn string = ''
@secure()
param teamsAdminWebhookUrl string = ''
param entraPollSchedule string = '0 */5 * * * *'
param intunePollSchedule string = '30 */15 * * * *'
@minValue(0)
@maxValue(720)
param enrollmentLookbackHours int = 0
@minValue(1)
@maxValue(1440)
param auditOverlapMinutes int = 15
param collectionEnabled bool = false
param teamsBotEnabled bool = false

var resourceToken = toLower(uniqueString(subscription().id, environmentName))
var resourceGroupName = 'rg-${environmentName}'
var routingConfigJson = base64ToString(routingConfigBase64)
var routingConfig = json(routingConfigJson)
var deviceRegisteredRouting = union(routingConfig.events.deviceRegistered, {
  user: concat([], routingConfig.events.deviceRegistered.user)
  admin: concat([], routingConfig.events.deviceRegistered.admin)
})
var deviceEnrolledRouting = union(routingConfig.events.deviceEnrolled, {
  user: concat([], routingConfig.events.deviceEnrolled.user)
  admin: concat([], routingConfig.events.deviceEnrolled.admin)
})
var deviceNoncompliantRouting = union(routingConfig.events.deviceNoncompliant, {
  user: concat([], routingConfig.events.deviceNoncompliant.user)
  admin: concat([], routingConfig.events.deviceNoncompliant.admin)
})
var validatedRoutingConfig = union(routingConfig, {
  events: union(routingConfig.events, {
    deviceRegistered: deviceRegisteredRouting
    deviceEnrolled: deviceEnrolledRouting
    deviceNoncompliant: deviceNoncompliantRouting
  })
})
var tags = {
  'azd-env-name': environmentName
  workload: 'device-notifications'
}

resource resourceGroup 'Microsoft.Resources/resourceGroups@2024-03-01' = {
  name: resourceGroupName
  location: location
  tags: tags
}

module resources 'resources.bicep' = {
  name: 'device-notifications'
  scope: resourceGroup
  params: {
    location: location
    existingWorkspaceResourceId: existingWorkspaceResourceId
    namePrefix: take(replace(environmentName, '-', ''), 12)
    resourceToken: resourceToken
    environmentName: environmentName
    tenantId: tenantId
    subscriptionId: subscription().subscriptionId
    resourceGroupName: resourceGroup.name
    routingConfigJson: string(validatedRoutingConfig)
    adminEmailRecipients: adminEmailRecipients
    emailSenderUpn: emailSenderUpn
    teamsAdminWebhookUrl: teamsAdminWebhookUrl
    entraPollSchedule: entraPollSchedule
    intunePollSchedule: intunePollSchedule
    enrollmentLookbackHours: enrollmentLookbackHours
    auditOverlapMinutes: auditOverlapMinutes
    collectionEnabled: collectionEnabled
    teamsBotEnabled: teamsBotEnabled
    tags: tags
  }
}

output AZURE_RESOURCE_GROUP string = resourceGroup.name
output AZURE_FUNCTION_APP_NAME string = resources.outputs.functionAppName
output AZURE_FUNCTION_APP_URL string = resources.outputs.functionAppUrl
output AZURE_STORAGE_ACCOUNT_NAME string = resources.outputs.storageAccountName
output AZURE_WORKLOAD_CLIENT_ID string = resources.outputs.workloadClientId
output AZURE_WORKLOAD_PRINCIPAL_ID string = resources.outputs.workloadPrincipalId
output TEAMS_BOT_APP_ID string = resources.outputs.workloadClientId
output TEAMS_BOT_NAME string = resources.outputs.botName
output TEAMS_APP_PACKAGE_VALUES string = '${resources.outputs.workloadClientId}|${tenantId}|${resources.outputs.functionAppUrl}'
