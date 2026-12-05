// ocr.bicep — OCR Pipeline (FastAPI, Celery worker, Google Gemini LLM)

@description('Region — must match the Managed Environment region.')
param location string

@description('Managed Environment ID.')
param managedEnvironmentId string

@description('Minimum replicas. 0 = serverless scale-to-zero, 1 = warm.')
param minReplicas int = 0

// ---------------------------------------------------------------------------
// Registry config
// ---------------------------------------------------------------------------
param registryServer string = ''
param registryUser string = ''
@secure()
param registryPassword string = ''

var hasRegistry = !empty(registryServer) && !empty(registryUser) && !empty(registryPassword)
var registryConfig = hasRegistry ? [
  {
    server: split(registryServer, '/')[0]
    username: registryUser
    passwordSecretRef: 'reg-pass'
  }
] : []
var registrySecret = hasRegistry ? [
  { name: 'reg-pass', value: registryPassword }
] : []

// Images
param ocrApiImage string
param ocrWorkerImage string

// Secrets
@secure()
param sermsApiKey string
@secure()
param prsApiKey string = ''
@secure()
param postgresPassword string
@secure()
param geminiApiKey string

// LLM config
param geminiModel string = 'gemini-3.5-flash-lite'

// Service configs
param redisHost string
param redisPort string = '6379'
param postgresHost string
param postgresPort string = '5432'
param mongoHost string
param mongoPort string = '27017'

// ---------------------------------------------------------------------------
// ocr-api: FastAPI REST API
// ---------------------------------------------------------------------------
resource ocrApi 'Microsoft.App/containerApps@2024-03-01' = {
  name: 'ocr-api'
  location: location
  properties: {
    managedEnvironmentId: managedEnvironmentId
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: { external: false, targetPort: 8010, transport: 'http', allowInsecure: true }
      registries: registryConfig
      secrets: concat(registrySecret, [
        { name: 'serms-api-key', value: sermsApiKey }
        { name: 'prs-api-key', value: prsApiKey }
        { name: 'callback-api-key', value: sermsApiKey }
        { name: 'pg-password', value: postgresPassword }
        { name: 'gemini-api-key', value: geminiApiKey }
      ])
    }
    template: {
      containers: [
        {
          name: 'ocr-api'
          image: ocrApiImage
          resources: { cpu: json('0.5'), memory: '1.0Gi' }
          env: [
            { name: 'APP_ENV', value: 'production' }
            { name: 'SERMS_API_KEY', secretRef: 'serms-api-key' }
            { name: 'PRS_API_KEY', secretRef: 'prs-api-key' }
            { name: 'CALLBACK_API_KEY', secretRef: 'callback-api-key' }
            { name: 'LLM_PROVIDER', value: 'gemini' }
            { name: 'GEMINI_API_KEY', secretRef: 'gemini-api-key' }
            { name: 'GEMINI_MODEL', value: geminiModel }
            { name: 'REDIS_URL', value: 'redis://${redisHost}:${redisPort}/0' }
            { name: 'MONGODB_URL', value: 'mongodb://${mongoHost}:${mongoPort}' }
            { name: 'MONGODB_DATABASE', value: 'ocr_pipeline' }
            { name: 'POSTGRES_URL', value: 'postgresql+asyncpg://ocr_user:${postgresPassword}@${postgresHost}:${postgresPort}/ocr_pipeline' }
            { name: 'EMBEDDING_MODEL', value: 'all-MiniLM-L6-v2' }
          ]
        }
      ]
      scale: {
        minReplicas: 1 // Keep 1 replica warm to eliminate 25s ML cold starts that exceed upstream timeouts
        maxReplicas: 2
        rules: [
          {
            name: 'http-scaler'
            http: { metadata: { concurrentRequests: '10' } }
          }
        ]
      }
    }
  }
}

// ---------------------------------------------------------------------------
// ocr-worker: Celery OCR processing worker
// ---------------------------------------------------------------------------
resource ocrWorker 'Microsoft.App/containerApps@2024-03-01' = {
  name: 'ocr-worker'
  location: location
  properties: {
    managedEnvironmentId: managedEnvironmentId
    configuration: {
      activeRevisionsMode: 'Single'
      registries: registryConfig
      secrets: concat(registrySecret, [
        { name: 'serms-api-key', value: sermsApiKey }
        { name: 'prs-api-key', value: prsApiKey }
        { name: 'callback-api-key', value: sermsApiKey }
        { name: 'pg-password', value: postgresPassword }
        { name: 'gemini-api-key', value: geminiApiKey }
      ])
    }
    template: {
      containers: [
        {
          name: 'ocr-worker'
          image: ocrWorkerImage
          command: [ 'celery' ]
          // --pool=solo runs single-process in MainProcess, avoiding prefork's 4s UP handshake timeout and double RAM footprint
          args: [ '-A', 'app.tasks.celery_app', 'worker', '--loglevel=info', '--pool=solo' ]
          resources: { cpu: json('1.0'), memory: '2.0Gi' }
          env: [
            { name: 'APP_ENV', value: 'production' }
            { name: 'SERMS_API_KEY', secretRef: 'serms-api-key' }
            { name: 'PRS_API_KEY', secretRef: 'prs-api-key' }
            { name: 'CALLBACK_API_KEY', secretRef: 'callback-api-key' }
            { name: 'LLM_PROVIDER', value: 'gemini' }
            { name: 'GEMINI_API_KEY', secretRef: 'gemini-api-key' }
            { name: 'GEMINI_MODEL', value: geminiModel }
            { name: 'REDIS_URL', value: 'redis://${redisHost}:${redisPort}/0' }
            { name: 'MONGODB_URL', value: 'mongodb://${mongoHost}:${mongoPort}' }
            { name: 'MONGODB_DATABASE', value: 'ocr_pipeline' }
            { name: 'POSTGRES_URL', value: 'postgresql+asyncpg://ocr_user:${postgresPassword}@${postgresHost}:${postgresPort}/ocr_pipeline' }
            { name: 'OMP_NUM_THREADS', value: '1' }
            { name: 'OMP_THREAD_LIMIT', value: '1' }
          ]
        }
      ]
      scale: {
        minReplicas: minReplicas
        maxReplicas: 2
        rules: [
          {
            name: 'celery-scaler'
            custom: {
              type: 'redis'
              metadata: {
                address: '${redisHost}:${redisPort}'
                listName: 'celery'
                listLength: '1'
              }
            }
          }
        ]
      }
    }
  }
}

output ocrApiFqdn string = ocrApi.properties.configuration.ingress.fqdn
