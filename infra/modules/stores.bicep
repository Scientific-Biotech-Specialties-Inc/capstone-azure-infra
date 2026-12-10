// stores.bicep — Shared persistent data stores (MySQL, Redis, Postgres, MongoDB)

@description('Region — must match the Managed Environment region.')
param location string

@description('Managed Environment ID.')
param managedEnvironmentId string

@description('Minimum replicas. 1 = always running, 0 = scale to zero.')
param minReplicas int = 1

@secure()
param mysqlRootPassword string

@secure()
param postgresPassword string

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

param mysqlImage string = 'docker.io/library/mysql:8.0'
param redisImage string = 'docker.io/library/redis:7-alpine'
param postgresImage string = 'docker.io/pgvector/pgvector:pg16'
param mongoImage string = 'docker.io/library/mongo:7'

@description('Keep MySQL data on an Azure File Share so it survives stop/restart/scale-to-zero. Disable if MySQL fails to start on the share.')
param persistMysql bool = false

@description('Keep MongoDB data on an Azure File Share so it survives stop/restart/scale-to-zero. Disable if MongoDB fails to start on the share.')
param persistMongo bool = false

@description('Size of each database file share in GiB.')
param dataShareQuotaGiB int = 5

@description('Enable MySQL binary logging on shared-mysql so SERMS differential backups (scripts/backup-serms.sh) can replay changes since the last full dump. 7-day binlog expiry matches the weekly full cycle.')
param enableMysqlBinlog bool = true

@description('Deploy the backup storage account + serms-backups Blob container (SERMS backup data lives in Azure Blob; the schedule lives in GitHub Actions).')
param enableSermsBackupStorage bool = true

// ---------------------------------------------------------------------------
// Persistent storage (Azure Files) for database data directories
// ---------------------------------------------------------------------------
// Without this, data lives inside the container and is erased whenever the replica stops.
// Name follows Axiom A-06 (deterministic, never hardcoded) so account rotation needs no config.
var persistAny = persistMysql || persistMongo
var deployStorageAccount = persistAny || enableSermsBackupStorage
var sermsBackupContainerName = 'serms-backups'
var storageAccountName = 'capst${uniqueString(subscription().subscriptionId, resourceGroup().id)}'

var mysqlArgs = enableMysqlBinlog ? [
  '--server-id=1'
  '--log-bin=mysql-bin'
  '--binlog-expire-logs-seconds=604800'
] : []
var managedEnvironmentName = last(split(managedEnvironmentId, '/'))

// mysql:8.0 and mongo:7 both run as uid/gid 999. SMB shares cannot chown, so the mount presents
// every file as owned by 999. nobrl avoids SMB byte-range lock errors from the database engines.
var dbMountOptions = 'uid=999,gid=999,dir_mode=0750,file_mode=0640,mfsymlinks,nobrl,cache=none'

resource storageAccount 'Microsoft.Storage/storageAccounts@2023-05-01' = if (deployStorageAccount) {
  name: storageAccountName
  location: location
  kind: 'StorageV2'
  sku: { name: 'Standard_LRS' }
  properties: {
    minimumTlsVersion: 'TLS1_2'
    allowBlobPublicAccess: false
    supportsHttpsTrafficOnly: true
    // Container Apps mounts Azure Files with the account key.
    allowSharedKeyAccess: true
  }
}

resource fileService 'Microsoft.Storage/storageAccounts/fileServices@2023-05-01' = if (persistAny) {
  parent: storageAccount
  name: 'default'
}

resource mysqlShare 'Microsoft.Storage/storageAccounts/fileServices/shares@2023-05-01' = if (persistMysql) {
  parent: fileService
  name: 'mysql-data'
  properties: { shareQuota: dataShareQuotaGiB }
}

resource mongoShare 'Microsoft.Storage/storageAccounts/fileServices/shares@2023-05-01' = if (persistMongo) {
  parent: fileService
  name: 'mongo-data'
  properties: { shareQuota: dataShareQuotaGiB }
}

// SERMS backups: private Blob container. Dumps contain expense data — never public, never in Git.
resource blobService 'Microsoft.Storage/storageAccounts/blobServices@2023-05-01' = if (deployStorageAccount) {
  parent: storageAccount
  name: 'default'
}

resource sermsBackupContainer 'Microsoft.Storage/storageAccounts/blobServices/containers@2023-05-01' = if (deployStorageAccount) {
  parent: blobService
  name: sermsBackupContainerName
  properties: { publicAccess: 'None' }
}

resource managedEnvironment 'Microsoft.App/managedEnvironments@2024-03-01' existing = {
  name: managedEnvironmentName
}

resource mysqlEnvStorage 'Microsoft.App/managedEnvironments/storages@2024-03-01' = if (persistMysql) {
  parent: managedEnvironment
  name: 'mysql-data'
  properties: {
    azureFile: {
      accountName: storageAccount.name
      accountKey: storageAccount!.listKeys().keys[0].value
      shareName: mysqlShare.name
      accessMode: 'ReadWrite'
    }
  }
}

resource mongoEnvStorage 'Microsoft.App/managedEnvironments/storages@2024-03-01' = if (persistMongo) {
  parent: managedEnvironment
  name: 'mongo-data'
  properties: {
    azureFile: {
      accountName: storageAccount.name
      accountKey: storageAccount!.listKeys().keys[0].value
      shareName: mongoShare.name
      accessMode: 'ReadWrite'
    }
  }
}

// ---------------------------------------------------------------------------
// Shared MySQL
// ---------------------------------------------------------------------------
resource mysqlDb 'Microsoft.App/containerApps@2024-03-01' = {
  name: 'shared-mysql'
  location: location
  properties: {
    managedEnvironmentId: managedEnvironmentId
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: { external: false, targetPort: 3306, transport: 'tcp', exposedPort: 3306 }
      registries: registryConfig
      secrets: concat([
        { name: 'root-password', value: mysqlRootPassword }
      ], registrySecret)
    }
    template: {
      containers: [
        {
          name: 'shared-mysql'
          image: mysqlImage
          args: mysqlArgs
          resources: { cpu: json('0.5'), memory: '1.0Gi' }
          env: [
            { name: 'MYSQL_ROOT_PASSWORD', secretRef: 'root-password' }
            { name: 'MYSQL_DATABASE', value: 'serms' }
            { name: 'MYSQL_USER', value: 'serms_user' }
            { name: 'MYSQL_PASSWORD', secretRef: 'root-password' }
          ]
          volumeMounts: persistMysql ? [
            { volumeName: 'mysql-data', mountPath: '/var/lib/mysql' }
          ] : []
        }
      ]
      volumes: persistMysql ? [
        {
          name: 'mysql-data'
          storageType: 'AzureFile'
          storageName: mysqlEnvStorage.name
          mountOptions: dbMountOptions
        }
      ] : []
      scale: { minReplicas: minReplicas, maxReplicas: 1 }
    }
  }
}

// ---------------------------------------------------------------------------
// Shared Redis
// ---------------------------------------------------------------------------
resource redis 'Microsoft.App/containerApps@2024-03-01' = {
  name: 'shared-redis'
  location: location
  properties: {
    managedEnvironmentId: managedEnvironmentId
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: { external: false, targetPort: 6379, transport: 'tcp', exposedPort: 6379 }
    }
    template: {
      containers: [
        {
          name: 'shared-redis'
          image: redisImage
          resources: { cpu: json('0.25'), memory: '0.5Gi' }
        }
      ]
      scale: { minReplicas: minReplicas, maxReplicas: 1 }
    }
  }
}

// ---------------------------------------------------------------------------
// Shared PostgreSQL + pgvector
// ---------------------------------------------------------------------------
resource postgres 'Microsoft.App/containerApps@2024-03-01' = {
  name: 'shared-postgres'
  location: location
  properties: {
    managedEnvironmentId: managedEnvironmentId
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: { external: false, targetPort: 5432, transport: 'tcp', exposedPort: 5432 }
      secrets: [
        { name: 'pg-password', value: postgresPassword }
      ]
    }
    template: {
      containers: [
        {
          name: 'shared-postgres'
          image: postgresImage
          resources: { cpu: json('0.5'), memory: '1.0Gi' }
          env: [
            { name: 'POSTGRES_USER', value: 'ocr_user' }
            { name: 'POSTGRES_PASSWORD', secretRef: 'pg-password' }
            { name: 'POSTGRES_DB', value: 'ocr_pipeline' }
          ]
        }
      ]
      scale: { minReplicas: minReplicas, maxReplicas: 1 }
    }
  }
}

// ---------------------------------------------------------------------------
// Shared MongoDB
// ---------------------------------------------------------------------------
resource mongo 'Microsoft.App/containerApps@2024-03-01' = {
  name: 'shared-mongo'
  location: location
  properties: {
    managedEnvironmentId: managedEnvironmentId
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: { transport: 'tcp', targetPort: 27017, exposedPort: 27017, external: false }
    }
    template: {
      containers: [
        {
          name: 'shared-mongo'
          image: mongoImage
          resources: { cpu: json('0.5'), memory: '1.0Gi' }
          volumeMounts: persistMongo ? [
            { volumeName: 'mongo-data', mountPath: '/data/db' }
          ] : []
        }
      ]
      volumes: persistMongo ? [
        {
          name: 'mongo-data'
          storageType: 'AzureFile'
          storageName: mongoEnvStorage.name
          mountOptions: dbMountOptions
        }
      ] : []
      scale: { minReplicas: minReplicas, maxReplicas: 1 }
    }
  }
}

output mysqlFqdn string = 'shared-mysql'
output redisFqdn string = 'shared-redis'
output postgresFqdn string = 'shared-postgres'
output mongoFqdn string = 'shared-mongo'
output dataStorageAccountName string = deployStorageAccount ? storageAccount.name : ''
output backupStorageAccountName string = enableSermsBackupStorage ? storageAccount.name : ''
output backupContainerName string = enableSermsBackupStorage ? sermsBackupContainerName : ''
