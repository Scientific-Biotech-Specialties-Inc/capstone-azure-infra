// apps.bicep — Modular orchestrator for all capstone microservices & subgroups

@description('Region — must match the Managed Environment region.')
param location string

@description('Managed Environment name (see main.bicep).')
param environmentName string

@description('ACR name (optional if using GHCR).')
param acrName string = ''

@description('Registry mode: ghcr or acr.')
param registryMode string = 'ghcr'

@description('GHCR organization or ACR login server.')
param registryServer string = ''

@description('Registry org/repo prefix for image paths (e.g. ghcr.io/scientific-biotech-specialties-inc).')
param registryOrg string = ''

@description('Registry username (optional for public GHCR, required for private/ACR).')
param registryUser string = ''

@secure()
@description('Registry password or GitHub PAT.')
param registryPassword string = ''

@description('Image tag to deploy. Default latest.')
param imageTag string = 'latest'

@description('Minimum replicas for Web/API apps. 0 = serverless scale-to-zero, 1 = warm.')
param minReplicas int = 0

// ---------------------------------------------------------------------------
// Module activation flags
// ---------------------------------------------------------------------------
param deployStores bool = true
param deployAuth bool = true
param deploySerms bool = true
param deployOcr bool = true
param deployPrs bool = false
param deployCms bool = false
param deployTicketing bool = false

// ---------------------------------------------------------------------------
// Secure secrets
// ---------------------------------------------------------------------------
@secure()
param mysqlRootPassword string
@secure()
param postgresPassword string
@secure()
param jwtSecret string
@secure()
param internalEncryptionKey string
@secure()
param sermsAppKey string = ''
@secure()
param authAppKey string = ''
@secure()
param supabaseAccessKey string = ''
@secure()
param supabaseSecretKey string = ''
@secure()
param aiServiceApiKey string = ''
@secure()
param prsApiKey string = ''
@secure()
param brevoApiKey string = ''
@secure()
param mailPassword string = ''
@secure()
param brevoWebhookSecret string = ''
@secure()
param authPublicKey string = ''

// ---------------------------------------------------------------------------
// External / Third-party non-secret configuration
// ---------------------------------------------------------------------------
param supabaseUrl string = ''
param supabaseBucket string = ''
param supabaseRegion string = ''
param supabaseEndpoint string = ''
param brevoBaseUrl string = 'https://api.brevo.com/v3'
param brevoWebhookHeader string = 'X-Brevo-Webhook-Secret'
param brevoTemplateWelcomeId string = '1'
param brevoTemplateResetId string = '2'
param brevoTemplateVerificationId string = '3'
param brevoTemplateConfirmationId string = '4'
// Placeholder only: the real sender lives in secrets.prod.json (mailFromAddress), out of this public repo.
param mailFromAddress string = 'noreply@sbsi.tech'
param mailFromName string = 'SBSI'
param vendorManagementUrl string = ''

// ---------------------------------------------------------------------------
// External subgroup URLs (used when subgroups are deployed on other subscriptions)
// ---------------------------------------------------------------------------
param externalSermsWebUrl string = ''
param externalSermsApiUrl string = ''
param externalPrsWebUrl string = ''
param externalPrsApiUrl string = ''
param externalCmsWebUrl string = ''
param externalCmsVendorUrl string = ''
param externalCmsContractUrl string = ''
param externalCmsSearchUrl string = ''
param externalCmsNotificationUrl string = ''
param externalCmsAiUrl string = ''
param externalCmsAnalyticsUrl string = ''
param externalTicketingWebUrl string = ''
param externalTicketingGatewayUrl string = ''

// External database hosts (used if deploying without local stores)
param externalMysqlHost string = ''
param externalRedisHost string = ''
param externalPostgresHost string = ''
param externalMongoHost string = ''

// ---------------------------------------------------------------------------
// Shared references
// ---------------------------------------------------------------------------
resource managedEnvironment 'Microsoft.App/managedEnvironments@2024-03-01' existing = {
  name: environmentName
}

// Compute image prefix
var imgPrefix = registryMode == 'acr' && !empty(acrName) ? '${acrName}.azurecr.io/' : (!empty(registryOrg) ? '${registryOrg}/' : (!empty(registryServer) ? '${registryServer}/' : ''))

// ---------------------------------------------------------------------------
// 1. Data Stores Module (Shared MySQL, Redis, Postgres, MongoDB)
// ---------------------------------------------------------------------------
module stores 'modules/stores.bicep' = if (deployStores) {
  name: 'stores-deploy'
  params: {
    location: location
    managedEnvironmentId: managedEnvironment.id
    minReplicas: 1 // Data stores keep 1 replica while active to retain in-memory state
    registryServer: registryServer
    registryUser: registryUser
    registryPassword: registryPassword
    mysqlRootPassword: mysqlRootPassword
    postgresPassword: postgresPassword
    mysqlImage: 'docker.io/library/mysql:8.0'
  }
}

var activeMysqlHost = deployStores ? stores!.outputs.mysqlFqdn : externalMysqlHost
var activeRedisHost = deployStores ? stores!.outputs.redisFqdn : externalRedisHost
var activePostgresHost = deployStores ? stores!.outputs.postgresFqdn : externalPostgresHost
var activeMongoHost = deployStores ? stores!.outputs.mongoFqdn : externalMongoHost

// ---------------------------------------------------------------------------
// 2. SERMS Module
// ---------------------------------------------------------------------------
module serms 'modules/serms.bicep' = if (deploySerms) {
  name: 'serms-deploy'
  params: {
    location: location
    managedEnvironmentId: managedEnvironment.id
    minReplicas: minReplicas
    registryServer: registryServer
    registryUser: registryUser
    registryPassword: registryPassword
    sermsWebImage: '${imgPrefix}serms-web:${imageTag}'
    sermsApiImage: '${imgPrefix}serms-api:${imageTag}'
    sermsAppKey: sermsAppKey
    mysqlPassword: mysqlRootPassword
    jwtSecret: jwtSecret
    aiServiceApiKey: aiServiceApiKey
    supabaseAccessKey: supabaseAccessKey
    supabaseSecretKey: supabaseSecretKey
    mysqlHost: activeMysqlHost
    redisHost: activeRedisHost
    authServiceUrl: 'http://auth-api'
    aiServiceUrl: 'http://ocr-api'
    supabaseUrl: supabaseUrl
    supabaseRegion: supabaseRegion
    supabaseBucket: supabaseBucket
    supabaseEndpoint: supabaseEndpoint
  }
}

// ---------------------------------------------------------------------------
// 3. OCR Pipeline Module
// ---------------------------------------------------------------------------
module ocr 'modules/ocr.bicep' = if (deployOcr) {
  name: 'ocr-deploy'
  params: {
    location: location
    managedEnvironmentId: managedEnvironment.id
    minReplicas: minReplicas
    registryServer: registryServer
    registryUser: registryUser
    registryPassword: registryPassword
    ocrApiImage: '${imgPrefix}ocr-api:${imageTag}'
    ocrWorkerImage: '${imgPrefix}ocr-api:${imageTag}'
    ocrOllamaImage: 'docker.io/ollama/ollama:latest'
    sermsApiKey: aiServiceApiKey
    prsApiKey: prsApiKey
    postgresPassword: postgresPassword
    redisHost: activeRedisHost
    postgresHost: activePostgresHost
    mongoHost: activeMongoHost
  }
}

// ---------------------------------------------------------------------------
// 4. PRS Module
// ---------------------------------------------------------------------------
module prs 'modules/prs.bicep' = if (deployPrs) {
  name: 'prs-deploy'
  params: {
    location: location
    managedEnvironmentId: managedEnvironment.id
    minReplicas: minReplicas
    registryServer: registryServer
    registryUser: registryUser
    registryPassword: registryPassword
    prsWebImage: '${imgPrefix}prs-web:${imageTag}'
    prsApiImage: '${imgPrefix}prs-api:${imageTag}'
    mysqlPassword: mysqlRootPassword
    jwtSecret: jwtSecret
    prsApiKey: prsApiKey
    mysqlHost: activeMysqlHost
    redisHost: activeRedisHost
    authServiceUrl: 'http://auth-api'
    ocrServiceUrl: 'http://ocr-api'
  }
}

// ---------------------------------------------------------------------------
// 5. CMS Module
// ---------------------------------------------------------------------------
module cms 'modules/cms.bicep' = if (deployCms) {
  name: 'cms-deploy'
  params: {
    location: location
    managedEnvironmentId: managedEnvironment.id
    minReplicas: minReplicas
    registryServer: registryServer
    registryUser: registryUser
    registryPassword: registryPassword
    cmsWebImage: '${imgPrefix}cms-web:${imageTag}'
    cmsBackendImage: '${imgPrefix}cms-backend:${imageTag}'
    mysqlPassword: mysqlRootPassword
    jwtSecret: jwtSecret
    internalEncryptionKey: internalEncryptionKey
    mysqlHost: activeMysqlHost
    redisHost: activeRedisHost
    authServiceUrl: 'http://auth-api'
  }
}

// ---------------------------------------------------------------------------
// 6. Ticketing Module
// ---------------------------------------------------------------------------
// Spec 0044: bump this to a commit SHA that CI built WITH the customer-ticketing-web job before the
// first deploy that includes the customer portal; older SHAs have no customer-ticketing-web image.
// c5a5515 (2026-12-02): requires a stable APP_KEY per backend service (see ticketingAppKeys).
param ticketingImageTag string = 'c5a551575dd8e07830a0bc05b2f03b118b45228e'

@secure()
@description('Laravel APP_KEY per ticketing backend service, keyed by container app name. Set in secrets.prod.json.')
param ticketingAppKeys object = {}

// Spec 0044: customer portal domain, shared Passport keypair, and customer token enforcement.
param customerPortalHostname string = ''
param customerPortalCertificateId string = ''
@secure()
param passportPrivateKey string = ''
@secure()
param passportPublicKey string = ''
param ticketingEdgeEnforce bool = false

module ticketing 'modules/ticketing.bicep' = if (deployTicketing) {
  name: 'ticketing-deploy'
  params: {
    location: location
    managedEnvironmentId: managedEnvironment.id
    minReplicas: minReplicas
    registryServer: registryServer
    registryUser: registryUser
    registryPassword: registryPassword
    ticketingWebImage: '${imgPrefix}ticketing-web:${ticketingImageTag}'
    ticketingGatewayImage: '${imgPrefix}ticketing-gateway:${ticketingImageTag}'
    ticketServiceImage: '${imgPrefix}ticket-service:${ticketingImageTag}'
    employeeServiceImage: '${imgPrefix}employee-service:${ticketingImageTag}'
    customerServiceImage: '${imgPrefix}customer-service:${ticketingImageTag}'
    configurationServiceImage: '${imgPrefix}configuration-service:${ticketingImageTag}'
    attachmentServiceImage: '${imgPrefix}attachment-service:${ticketingImageTag}'
    messagingServiceImage: '${imgPrefix}messaging-service:${ticketingImageTag}'
    notificationServiceImage: '${imgPrefix}notification-service:${ticketingImageTag}'
    analyticsServiceImage: '${imgPrefix}analytics-service:${ticketingImageTag}'
    aiServiceImage: '${imgPrefix}ai-service:${ticketingImageTag}'
    customerPortalImage: '${imgPrefix}customer-ticketing-web:${ticketingImageTag}'
    customerPortalHostname: customerPortalHostname
    customerPortalCertificateId: customerPortalCertificateId
    passportPrivateKey: passportPrivateKey
    passportPublicKey: passportPublicKey
    ticketingEdgeEnforce: ticketingEdgeEnforce
    appKeys: ticketingAppKeys
    mysqlPassword: mysqlRootPassword
    jwtSecret: jwtSecret
    internalEncryptionKey: internalEncryptionKey
    authPublicKey: authPublicKey
    mysqlHost: activeMysqlHost
    redisHost: activeRedisHost
    mongoHost: activeMongoHost
    // Permanent front-door domain: survives auth account rotations (auth-proxy routes /api/* to auth-api).
    authServiceUrl: deployAuth ? 'http://auth-api' : 'https://sbsi.tech'
  }
}

// ---------------------------------------------------------------------------
// 7. Central Auth Module & Nginx Gateway Front Door
// ---------------------------------------------------------------------------
var routedSermsWebUrl = deploySerms ? 'http://${serms!.outputs.sermsWebFqdn}' : externalSermsWebUrl
var routedSermsApiUrl = deploySerms ? 'http://${serms!.outputs.sermsApiFqdn}' : externalSermsApiUrl
var routedPrsWebUrl = deployPrs ? 'http://${prs!.outputs.prsWebFqdn}' : externalPrsWebUrl
var routedPrsApiUrl = deployPrs ? 'http://${prs!.outputs.prsApiFqdn}' : externalPrsApiUrl
var routedCmsWebUrl = deployCms ? 'http://${cms!.outputs.cmsWebFqdn}' : externalCmsWebUrl
var routedCmsVendorUrl = deployCms ? 'http://${cms!.outputs.vendorManagementFqdn}' : externalCmsVendorUrl
var routedCmsContractUrl = deployCms ? 'http://${cms!.outputs.contractManagementFqdn}' : externalCmsContractUrl
var routedCmsSearchUrl = deployCms ? 'http://${cms!.outputs.searchFqdn}' : externalCmsSearchUrl
var routedCmsNotificationUrl = deployCms ? 'http://${cms!.outputs.notificationFqdn}' : externalCmsNotificationUrl
var routedCmsAiUrl = deployCms ? 'http://${cms!.outputs.aiServiceFqdn}' : externalCmsAiUrl
var routedCmsAnalyticsUrl = deployCms ? 'http://${cms!.outputs.analyticsServiceFqdn}' : externalCmsAnalyticsUrl
var routedTicketingWebUrl = deployTicketing ? 'http://${ticketing!.outputs.ticketingWebFqdn}' : externalTicketingWebUrl
var routedTicketingGatewayUrl = deployTicketing ? 'http://${ticketing!.outputs.ticketingGatewayFqdn}' : externalTicketingGatewayUrl

module auth 'modules/auth.bicep' = if (deployAuth) {
  name: 'auth-deploy'
  params: {
    location: location
    managedEnvironmentId: managedEnvironment.id
    minReplicas: minReplicas
    registryServer: registryServer
    registryUser: registryUser
    registryPassword: registryPassword
    authProxyImage: '${imgPrefix}auth-proxy:${imageTag}'
    authWebImage: '${imgPrefix}auth-web:${imageTag}'
    authApiImage: '${imgPrefix}auth-api:${imageTag}'
    authAppKey: authAppKey
    mysqlPassword: mysqlRootPassword
    internalEncryptionKey: internalEncryptionKey
    mailPassword: mailPassword
    brevoApiKey: brevoApiKey
    mysqlHost: activeMysqlHost
    redisHost: activeRedisHost
    brevoBaseUrl: brevoBaseUrl
    brevoWebhookSecret: brevoWebhookSecret
    brevoWebhookHeader: brevoWebhookHeader
    brevoTemplateWelcomeId: brevoTemplateWelcomeId
    brevoTemplateResetId: brevoTemplateResetId
    brevoTemplateVerificationId: brevoTemplateVerificationId
    brevoTemplateConfirmationId: brevoTemplateConfirmationId
    mailFromAddress: mailFromAddress
    mailFromName: mailFromName
    vendorManagementUrl: vendorManagementUrl
    sermsWebUrl: routedSermsWebUrl
    sermsApiUrl: routedSermsApiUrl
    prsWebUrl: routedPrsWebUrl
    prsApiUrl: routedPrsApiUrl
    cmsWebUrl: routedCmsWebUrl
    cmsVendorUrl: routedCmsVendorUrl
    cmsContractUrl: routedCmsContractUrl
    cmsSearchUrl: routedCmsSearchUrl
    cmsNotificationUrl: routedCmsNotificationUrl
    cmsAiUrl: routedCmsAiUrl
    cmsAnalyticsUrl: routedCmsAnalyticsUrl
    ticketingWebUrl: routedTicketingWebUrl
    ticketingGatewayUrl: routedTicketingGatewayUrl
  }
}

output authProxyFqdn string = deployAuth ? auth!.outputs.authProxyFqdn : ''
output authApiFqdn string = deployAuth ? auth!.outputs.authApiFqdn : ''
output authWebFqdn string = deployAuth ? auth!.outputs.authWebFqdn : ''
output sermsWebFqdn string = deploySerms ? serms!.outputs.sermsWebFqdn : externalSermsWebUrl
output sermsApiFqdn string = deploySerms ? serms!.outputs.sermsApiFqdn : externalSermsApiUrl
output prsWebFqdn string = deployPrs ? prs!.outputs.prsWebFqdn : externalPrsWebUrl
output prsApiFqdn string = deployPrs ? prs!.outputs.prsApiFqdn : externalPrsApiUrl
output cmsWebFqdn string = deployCms ? cms!.outputs.cmsWebFqdn : externalCmsWebUrl
output ticketingWebFqdn string = deployTicketing ? ticketing!.outputs.ticketingWebFqdn : externalTicketingWebUrl
output customerPortalFqdn string = deployTicketing ? ticketing!.outputs.customerPortalFqdn : ''