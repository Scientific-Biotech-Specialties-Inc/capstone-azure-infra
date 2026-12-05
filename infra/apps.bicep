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

@description('Registry username (optional for public GHCR, required for private/ACR).')
param registryUser string = ''

@secure()
@description('Registry password or GitHub PAT.')
param registryPassword string = ''

@description('Image tag to deploy. Default latest.')
param imageTag string = 'latest'

@description('Image tag for CMS images. Set to the published CMS commit SHA for bootstrap.')
param cmsImageTag string = imageTag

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

@description('Keep shared-mysql / shared-mongo data on Azure Files volumes (stores.bicep). Opt-in: switching it on restarts both databases onto empty shares once. deploy.ps1 -PersistDatabases sets it, and keeps it on once the volumes exist.')
param persistDatabases bool = false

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
param geminiApiKey string = ''
@secure()
param prsApiKey string = ''
@secure()
param brevoApiKey string = ''
@secure()
param mailPassword string = ''
@secure()
param sermsMailUsername string = ''
@secure()
param sermsMailPassword string = ''
@secure()
param brevoWebhookSecret string = ''
@secure()
param authPublicKey string = ''
@secure()
param cmsAppKey string = ''
@secure()
param cmsFieldEncryptionKey string = ''
@secure()
param cmsPostgresPassword string = ''
@secure()
param cmsMeilisearchKey string = ''

// ---------------------------------------------------------------------------
// External / Third-party non-secret configuration
// ---------------------------------------------------------------------------
param supabaseUrl string = ''
param supabaseBucket string = ''
param supabaseRegion string = ''
param supabaseEndpoint string = ''
param geminiModel string = 'gemini-3.5-flash-lite'
param brevoBaseUrl string = 'https://api.brevo.com/v3'
param brevoWebhookHeader string = 'X-Brevo-Webhook-Secret'
param mailMailer string = 'log'
param mailFromAddress string = 'noreply@sbsi.tech'
param mailFromName string = 'SBSI'
param sermsMailMailer string = 'smtp'
param sermsMailHost string = 'smtp-relay.brevo.com'
param sermsMailPort string = '587'
param sermsMailFromName string = 'SBSI SERMS'
param emailNotificationsProvider string = 'brevo'
param frontendUrl string = 'https://sbsi.tech'
param customDomainHostname string = ''
param customDomainCertificateId string = ''
param brevoTemplateWelcome string = '4'
param brevoTemplateReset string = '5'
param brevoTemplateVerify string = '6'
param brevoTemplateChanged string = '7'
param vendorManagementUrl string = ''
param cmsPostgresUsername string = ''
param cmsMeilisearchUrl string = ''
param externalAuthUrl string = 'https://auth-proxy.ashyisland-db3cde0b.eastasia.azurecontainerapps.io'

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
var imgPrefix = registryMode == 'acr' && !empty(acrName) ? '${acrName}.azurecr.io/' : (!empty(registryServer) ? '${registryServer}/' : '')
var cleanRegistryServer = !empty(registryServer) ? split(registryServer, '/')[0] : ''

// ---------------------------------------------------------------------------
// 1. Data Stores Module (Shared MySQL, Redis, Postgres, MongoDB)
// ---------------------------------------------------------------------------
module stores 'modules/stores.bicep' = if (deployStores) {
  name: 'stores-deploy'
  params: {
    location: location
    managedEnvironmentId: managedEnvironment.id
    minReplicas: 1 // Data stores keep 1 replica while active to retain in-memory state
    registryServer: registryMode == 'acr' ? cleanRegistryServer : ''
    registryUser: registryMode == 'acr' ? registryUser : ''
    registryPassword: registryMode == 'acr' ? registryPassword : ''
    mysqlRootPassword: mysqlRootPassword
    postgresPassword: postgresPassword
    mysqlImage: registryMode == 'acr' ? '${imgPrefix}mysql-init:${imageTag}' : 'docker.io/library/mysql:8.0'
    persistMysql: persistDatabases
    persistMongo: persistDatabases
  }
}

var activeMysqlHost = deployStores ? stores!.outputs.mysqlFqdn : externalMysqlHost
var activeRedisHost = deployStores ? stores!.outputs.redisFqdn : externalRedisHost
var activePostgresHost = deployStores ? stores!.outputs.postgresFqdn : externalPostgresHost
var activeMongoHost = deployStores ? stores!.outputs.mongoFqdn : externalMongoHost

// ---------------------------------------------------------------------------
// 2. SERMS Module
// ---------------------------------------------------------------------------
var sermsCmsContractUrl = deployCms ? 'http://${cms!.outputs.contractManagementFqdn}/api' : (!empty(externalCmsContractUrl) ? '${externalCmsContractUrl}/api/contract' : '')
var sermsCmsVendorUrl = deployCms ? 'http://${cms!.outputs.vendorManagementFqdn}/api' : (!empty(externalCmsVendorUrl) ? '${externalCmsVendorUrl}/api/vendor' : '')
var sermsTsApiUrl = deployTicketing ? 'http://${ticketing!.outputs.ticketingGatewayFqdn}/api/ticket' : (!empty(externalTicketingGatewayUrl) ? '${externalTicketingGatewayUrl}/api/ticket' : '')
var sermsTsReimbursementStatusUrl = !empty(sermsTsApiUrl) ? '${sermsTsApiUrl}/internal/reimbursements/status' : ''

module serms 'modules/serms.bicep' = if (deploySerms) {
  name: 'serms-deploy'
  params: {
    location: location
    managedEnvironmentId: managedEnvironment.id
    minReplicas: minReplicas
    registryServer: cleanRegistryServer
    registryUser: registryUser
    registryPassword: registryPassword
    sermsWebImage: '${imgPrefix}serms-web:${imageTag}'
    sermsApiImage: '${imgPrefix}serms-api:${imageTag}'
    sermsAppKey: sermsAppKey
    mysqlPassword: mysqlRootPassword
    jwtSecret: jwtSecret
    aiServiceApiKey: aiServiceApiKey
    internalServiceSecret: internalEncryptionKey
    supabaseAccessKey: supabaseAccessKey
    supabaseSecretKey: supabaseSecretKey
    mysqlHost: activeMysqlHost
    redisHost: activeRedisHost
    authServiceUrl: 'http://auth-api'
    aiServiceUrl: 'http://ocr-api'
    cmsContractUrl: sermsCmsContractUrl
    cmsVendorUrl: sermsCmsVendorUrl
    tsApiUrl: sermsTsApiUrl
    tsReimbursementStatusUrl: sermsTsReimbursementStatusUrl
    supabaseUrl: supabaseUrl
    supabaseRegion: supabaseRegion
    supabaseBucket: supabaseBucket
    supabaseEndpoint: supabaseEndpoint
    sermsFrontendUrl: '${frontendUrl}/serms'
    sermsMailMailer: sermsMailMailer
    sermsMailHost: sermsMailHost
    sermsMailPort: sermsMailPort
    sermsMailUsername: sermsMailUsername
    sermsMailPassword: sermsMailPassword
    sermsMailFromAddress: mailFromAddress
    sermsMailFromName: sermsMailFromName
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
    registryServer: cleanRegistryServer
    registryUser: registryUser
    registryPassword: registryPassword
    ocrApiImage: '${imgPrefix}ocr-api:${imageTag}'
    ocrWorkerImage: '${imgPrefix}ocr-api:${imageTag}'
    sermsApiKey: aiServiceApiKey
    prsApiKey: prsApiKey
    postgresPassword: postgresPassword
    geminiApiKey: geminiApiKey
    geminiModel: geminiModel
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
    registryServer: cleanRegistryServer
    registryUser: registryUser
    registryPassword: registryPassword
    prsWebImage: '${imgPrefix}prs-web:${imageTag}'
    prsApiImage: '${imgPrefix}prs-api:${imageTag}'
    mysqlPassword: mysqlRootPassword
    jwtSecret: jwtSecret
    prsApiKey: prsApiKey
    internalServiceSecret: internalEncryptionKey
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
    registryServer: cleanRegistryServer
    registryUser: registryUser
    registryPassword: registryPassword
    cmsWebImage: '${imgPrefix}cms-web:${cmsImageTag}'
    cmsBackendImagePrefix: imgPrefix
    cmsBackendImageTag: cmsImageTag
    mysqlPassword: mysqlRootPassword
    jwtSecret: jwtSecret
    internalServiceSecret: internalEncryptionKey
    appKey: !empty(cmsAppKey) ? cmsAppKey : 'base64:c1NtUjM1UGxhY2Vob2xkZXJLZXkxMjM0NTY3ODkwMTI='
    fieldEncryptionKey: !empty(cmsFieldEncryptionKey) ? cmsFieldEncryptionKey : internalEncryptionKey
    postgresPassword: !empty(cmsPostgresPassword) ? cmsPostgresPassword : postgresPassword
    meilisearchKey: !empty(cmsMeilisearchKey) ? cmsMeilisearchKey : internalEncryptionKey
    mysqlHost: activeMysqlHost
    redisHost: activeRedisHost
    postgresHost: activePostgresHost
    postgresUsername: !empty(cmsPostgresUsername) ? cmsPostgresUsername : 'ocr_user'
    mongoHost: activeMongoHost
    meilisearchUrl: cmsMeilisearchUrl
    authServiceUrl: deployAuth ? 'http://auth-api/api' : '${externalAuthUrl}/api'
    defaultDomain: managedEnvironment.properties.defaultDomain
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
    registryServer: cleanRegistryServer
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
    registryServer: cleanRegistryServer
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
    mailMailer: mailMailer
    mailFromAddress: mailFromAddress
    mailFromName: mailFromName
    emailNotificationsProvider: emailNotificationsProvider
    frontendUrl: frontendUrl
    customDomainHostname: customDomainHostname
    customDomainCertificateId: customDomainCertificateId
    brevoTemplateWelcome: brevoTemplateWelcome
    brevoTemplateReset: brevoTemplateReset
    brevoTemplateVerify: brevoTemplateVerify
    brevoTemplateChanged: brevoTemplateChanged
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
output vendorManagementFqdn string = deployCms ? cms!.outputs.vendorManagementFqdn : externalCmsVendorUrl
output contractManagementFqdn string = deployCms ? cms!.outputs.contractManagementFqdn : externalCmsContractUrl
output searchFqdn string = deployCms ? cms!.outputs.searchFqdn : externalCmsSearchUrl
output notificationFqdn string = deployCms ? cms!.outputs.notificationFqdn : externalCmsNotificationUrl
output aiServiceFqdn string = deployCms ? cms!.outputs.aiServiceFqdn : externalCmsAiUrl
output analyticsServiceFqdn string = deployCms ? cms!.outputs.analyticsServiceFqdn : externalCmsAnalyticsUrl
output ticketingWebFqdn string = deployTicketing ? ticketing!.outputs.ticketingWebFqdn : externalTicketingWebUrl
output customerPortalFqdn string = deployTicketing ? ticketing!.outputs.customerPortalFqdn : ''
