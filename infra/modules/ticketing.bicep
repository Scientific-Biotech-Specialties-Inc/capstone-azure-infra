// ticketing.bicep — Ticketing System (TS) Subgroup Module
// Includes public frontend (ticketing-web), public gateway (ticketing-gateway),
// and 9 internal microservices with scale-to-zero serverless configuration.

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
param ticketingWebImage string = 'docker.io/library/nginx:alpine'
param ticketingGatewayImage string = 'docker.io/library/nginx:alpine'
param ticketServiceImage string = 'docker.io/library/nginx:alpine'
param employeeServiceImage string = 'docker.io/library/nginx:alpine'
param customerServiceImage string = 'docker.io/library/nginx:alpine'
param configurationServiceImage string = 'docker.io/library/nginx:alpine'
param attachmentServiceImage string = 'docker.io/library/nginx:alpine'
param messagingServiceImage string = 'docker.io/library/nginx:alpine'
param notificationServiceImage string = 'docker.io/library/nginx:alpine'
param analyticsServiceImage string = 'docker.io/library/nginx:alpine'
param aiServiceImage string = 'docker.io/library/nginx:alpine'
@description('Customer portal (customer build of the React SPA with the customer edge nginx). Spec 0044.')
param customerPortalImage string = 'docker.io/library/nginx:alpine'

// Customer portal custom domain (spec 0044). Empty hostname = Azure default FQDN only.
@description('Custom hostname for the customer portal, e.g. support.sbsi.tech. Empty = none.')
param customerPortalHostname string = ''
@description('Managed certificate resource id (<managedEnvironmentId>/managedCertificates/<name>). Empty = hostname added without a binding.')
param customerPortalCertificateId string = ''

// Shared Passport keypair so customer tokens verify in every service (spec 0044).
@secure()
@description('Passport private key. Only customer-service (the token issuer) receives it.')
param passportPrivateKey string = ''
@secure()
@description('Passport public key. Every ticketing service receives it.')
param passportPublicKey string = ''

@description('Refuse customer tokens on traffic the staff gateway marks X-Ticketing-Edge: staff (spec 0044, AC-13). Turn on after the customer portal is verified.')
param ticketingEdgeEnforce bool = false

// Shared env/secrets
@secure()
param mysqlPassword string = ''
@secure()
param jwtSecret string = ''
@secure()
param authPublicKey string = ''
@secure()
param internalEncryptionKey string = ''

param mysqlHost string = ''
param redisHost string = ''
param mongoHost string = ''
param authServiceUrl string = 'https://sbsi.tech'

// Laravel APP_KEY per backend service. Since ticketing c5a5515 the containers refuse to start in
// production without one. Keys must stay stable across deploys: set them in secrets.prod.json
// (ticketingAppKeys), keyed by container app name, e.g. { "ticket-service": "base64:..." }.
@secure()
param appKeys object = {}

// ClamAV daemon for attachment / AI upload malware scanning (attachment-service TS084/TS085).
// TCP apps cannot wake from zero in Container Apps, so keep minReplicas 1 while uploads are used
// and stop it with scale.ps1 when idle. Needs ~2 GiB RAM for the signature database.
param deployClamav bool = true
param clamavImage string = 'docker.io/clamav/clamav:stable'
param clamavMinReplicas int = 1

func appKeySecret(key string) array => empty(key) ? [] : [{ name: 'app-key', value: key }]
func appKeyEnv(key string) array => empty(key) ? [] : [{ name: 'APP_KEY', secretRef: 'app-key' }]

var clamavEnv = deployClamav ? [
  { name: 'CLAMAV_HOST', value: 'clamav' }
  { name: 'CLAMAV_PORT', value: '3310' }
] : []

var commonSecrets = concat(registrySecret, [
  { name: 'db-password', value: mysqlPassword }
  { name: 'jwt-secret', value: jwtSecret }
  { name: 'auth-public-key', value: authPublicKey }
  { name: 'internal-encryption-key', value: internalEncryptionKey }
  { name: 'passport-public-key', value: passportPublicKey }
])

var commonEnv = [
  { name: 'APP_ENV', value: 'production' }
  { name: 'APP_DEBUG', value: 'false' }
  { name: 'DB_CONNECTION', value: 'mysql' }
  { name: 'DB_HOST', value: mysqlHost }
  { name: 'DB_PORT', value: '3306' }
  { name: 'DB_DATABASE', value: 'ticketing_prod' }
  { name: 'DB_USERNAME', value: 'root' }
  { name: 'DB_PASSWORD', secretRef: 'db-password' }
  { name: 'REDIS_HOST', value: redisHost }
  { name: 'REDIS_PORT', value: '6379' }
  { name: 'AUTH_REDIS_HOST', value: redisHost }
  { name: 'CACHE_DRIVER', value: 'redis' }
  { name: 'QUEUE_CONNECTION', value: 'redis' }
  // BROADCAST_DRIVER=reverb points at a Reverb server that does not exist in Container Apps, and
  // ShouldBroadcastNow events (e.g. TicketChanged) then return 500 after the row is saved.
  // LOG_CHANNEL=stack writes to a file only, so errors never reach `az containerapp logs`.
  { name: 'BROADCAST_DRIVER', value: 'log' }
  { name: 'LOG_CHANNEL', value: 'stderr' }
  { name: 'JWT_SECRET', secretRef: 'jwt-secret' }
  { name: 'INTERNAL_TOKEN', secretRef: 'internal-encryption-key' }
  { name: 'INTERNAL_SERVICE_SECRET', secretRef: 'internal-encryption-key' }
  { name: 'AUTH_PUBLIC_KEY', secretRef: 'auth-public-key' }
  { name: 'AUTH_SERVICE_URL', value: authServiceUrl }
  { name: 'PASSPORT_PUBLIC_KEY', secretRef: 'passport-public-key' }
  { name: 'TICKETING_EDGE_ENFORCE', value: ticketingEdgeEnforce ? 'true' : 'false' }
  // Service-to-service addresses. The code falls back to http://<service>:8000 (docker-compose),
  // but in Container Apps internal HTTP apps are reached on port 80 by app name, so :8000 times
  // out (e.g. "Max-open-ticket policy is temporarily unavailable" on ticket creation).
  { name: 'TICKET_SERVICE_URL', value: 'http://ticket-service' }
  { name: 'EMPLOYEE_SERVICE_URL', value: 'http://employee-service' }
  { name: 'CUSTOMER_SERVICE_URL', value: 'http://customer-service' }
  { name: 'CONFIGURATION_SERVICE_URL', value: 'http://configuration-service' }
  { name: 'ATTACHMENT_SERVICE_URL', value: 'http://attachment-service' }
  { name: 'MESSAGING_SERVICE_URL', value: 'http://messaging-service' }
  { name: 'NOTIFICATION_SERVICE_URL', value: 'http://notification-service' }
  { name: 'ANALYTICS_SERVICE_URL', value: 'http://analytics-service' }
  { name: 'AI_SERVICE_URL', value: 'http://ai-service' }
]

// ---------------------------------------------------------------------------
// 1. ticketing-web: React frontend SPA (port 5005) - External
// ---------------------------------------------------------------------------
resource ticketingWeb 'Microsoft.App/containerApps@2024-03-01' = {
  name: 'ticketing-web'
  location: location
  properties: {
    managedEnvironmentId: managedEnvironmentId
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: { external: true, targetPort: 5005, transport: 'http', allowInsecure: true }
      registries: registryConfig
      secrets: registrySecret
    }
    template: {
      containers: [
        {
          name: 'ticketing-web'
          image: ticketingWebImage
          resources: { cpu: json('0.25'), memory: '0.5Gi' }
          env: [
            { name: 'GATEWAY_URL', value: 'https://${ticketingGateway.properties.configuration.ingress.fqdn}' }
          ]
        }
      ]
      scale: {
        minReplicas: minReplicas
        maxReplicas: 2
        rules: [
          {
            name: 'http-scaler'
            http: { metadata: { concurrentRequests: '20' } }
          }
        ]
      }
    }
  }
}

// ---------------------------------------------------------------------------
// 2. ticketing-gateway: Nginx Gateway (port 80) - External
// ---------------------------------------------------------------------------
resource ticketingGateway 'Microsoft.App/containerApps@2024-03-01' = {
  name: 'ticketing-gateway'
  location: location
  properties: {
    managedEnvironmentId: managedEnvironmentId
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: { external: true, targetPort: 80, transport: 'http', allowInsecure: true }
      registries: registryConfig
      secrets: commonSecrets
    }
    template: {
      containers: [
        {
          name: 'ticketing-gateway'
          image: ticketingGatewayImage
          resources: { cpu: json('0.25'), memory: '0.5Gi' }
          env: [
            { name: 'APP_ENV', value: 'production' }
            { name: 'DB_HOST', value: mysqlHost }
            { name: 'DB_DATABASE', value: 'ticketing_prod' }
            { name: 'DB_PASSWORD', secretRef: 'db-password' }
            { name: 'REDIS_HOST', value: redisHost }
            { name: 'AUTH_SERVICE_URL', value: authServiceUrl }
            { name: 'JWT_SECRET', secretRef: 'jwt-secret' }
            { name: 'INTERNAL_SERVICE_SECRET', secretRef: 'internal-encryption-key' }
            { name: 'TICKET_SERVICE_URL', value: 'http://${ticketService.properties.configuration.ingress.fqdn}' }
            { name: 'EMPLOYEE_SERVICE_URL', value: 'http://${employeeService.properties.configuration.ingress.fqdn}' }
            { name: 'CUSTOMER_SERVICE_URL', value: 'http://${customerService.properties.configuration.ingress.fqdn}' }
            { name: 'CONFIGURATION_SERVICE_URL', value: 'http://${configurationService.properties.configuration.ingress.fqdn}' }
            { name: 'ATTACHMENT_SERVICE_URL', value: 'http://${attachmentService.properties.configuration.ingress.fqdn}' }
            { name: 'MESSAGING_SERVICE_URL', value: 'http://${messagingService.properties.configuration.ingress.fqdn}' }
            { name: 'ANALYTICS_SERVICE_URL', value: 'http://${analyticsService.properties.configuration.ingress.fqdn}' }
            { name: 'NOTIFICATION_SERVICE_URL', value: 'http://${notificationService.properties.configuration.ingress.fqdn}' }
            { name: 'AI_SERVICE_URL', value: 'http://${aiService.properties.configuration.ingress.fqdn}' }
          ]
        }
      ]
      scale: {
        minReplicas: minReplicas
        maxReplicas: 2
        rules: [
          {
            name: 'http-scaler'
            http: { metadata: { concurrentRequests: '20' } }
          }
        ]
      }
    }
  }
}

// ---------------------------------------------------------------------------
// 3. ticket-service: Core Ticket Lifecycle & SLA Engine (port 8000) - Internal
// ---------------------------------------------------------------------------
resource ticketService 'Microsoft.App/containerApps@2024-03-01' = {
  name: 'ticket-service'
  location: location
  properties: {
    managedEnvironmentId: managedEnvironmentId
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: { external: false, targetPort: 8000, transport: 'http', allowInsecure: true }
      registries: registryConfig
      secrets: concat(commonSecrets, appKeySecret(appKeys[?'ticket-service'] ?? ''))
    }
    template: {
      containers: [
        {
          name: 'ticket-service'
          image: ticketServiceImage
          resources: { cpu: json('0.25'), memory: '0.5Gi' }
          env: concat(commonEnv, appKeyEnv(appKeys[?'ticket-service'] ?? ''))
        }
      ]
      scale: {
        minReplicas: minReplicas
        maxReplicas: 2
        rules: [
          {
            name: 'http-scaler'
            http: { metadata: { concurrentRequests: '20' } }
          }
        ]
      }
    }
  }
}

// ---------------------------------------------------------------------------
// 4. employee-service: Employee Profiles & Assignments (port 8000) - Internal
// ---------------------------------------------------------------------------
resource employeeService 'Microsoft.App/containerApps@2024-03-01' = {
  name: 'employee-service'
  location: location
  properties: {
    managedEnvironmentId: managedEnvironmentId
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: { external: false, targetPort: 8000, transport: 'http', allowInsecure: true }
      registries: registryConfig
      secrets: concat(commonSecrets, appKeySecret(appKeys[?'employee-service'] ?? ''))
    }
    template: {
      containers: [
        {
          name: 'employee-service'
          image: employeeServiceImage
          resources: { cpu: json('0.25'), memory: '0.5Gi' }
          env: concat(commonEnv, appKeyEnv(appKeys[?'employee-service'] ?? ''))
        }
      ]
      scale: {
        minReplicas: minReplicas
        maxReplicas: 2
        rules: [
          {
            name: 'http-scaler'
            http: { metadata: { concurrentRequests: '20' } }
          }
        ]
      }
    }
  }
}

// ---------------------------------------------------------------------------
// 5. customer-service: Customer Management & OAuth (port 8000) - Internal
// ---------------------------------------------------------------------------
resource customerService 'Microsoft.App/containerApps@2024-03-01' = {
  name: 'customer-service'
  location: location
  properties: {
    managedEnvironmentId: managedEnvironmentId
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: { external: false, targetPort: 8000, transport: 'http', allowInsecure: true }
      registries: registryConfig
      // Only customer-service (the Passport token issuer) holds the private key (spec 0044).
      secrets: concat(commonSecrets, appKeySecret(appKeys[?'customer-service'] ?? ''), [
        { name: 'passport-private-key', value: passportPrivateKey }
      ])
    }
    template: {
      containers: [
        {
          name: 'customer-service'
          image: customerServiceImage
          resources: { cpu: json('0.25'), memory: '0.5Gi' }
          env: concat(commonEnv, appKeyEnv(appKeys[?'customer-service'] ?? ''), [
            { name: 'PASSPORT_PRIVATE_KEY', secretRef: 'passport-private-key' }
          ])
        }
      ]
      scale: {
        minReplicas: minReplicas
        maxReplicas: 2
        rules: [
          {
            name: 'http-scaler'
            http: { metadata: { concurrentRequests: '20' } }
          }
        ]
      }
    }
  }
}

// ---------------------------------------------------------------------------
// 6. configuration-service: System, SLA & Category Config (port 8000) - Internal
// ---------------------------------------------------------------------------
resource configurationService 'Microsoft.App/containerApps@2024-03-01' = {
  name: 'configuration-service'
  location: location
  properties: {
    managedEnvironmentId: managedEnvironmentId
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: { external: false, targetPort: 8000, transport: 'http', allowInsecure: true }
      registries: registryConfig
      secrets: concat(commonSecrets, appKeySecret(appKeys[?'configuration-service'] ?? ''))
    }
    template: {
      containers: [
        {
          name: 'configuration-service'
          image: configurationServiceImage
          resources: { cpu: json('0.25'), memory: '0.5Gi' }
          env: concat(commonEnv, appKeyEnv(appKeys[?'configuration-service'] ?? ''))
        }
      ]
      scale: {
        minReplicas: minReplicas
        maxReplicas: 2
        rules: [
          {
            name: 'http-scaler'
            http: { metadata: { concurrentRequests: '20' } }
          }
        ]
      }
    }
  }
}

// ---------------------------------------------------------------------------
// 7. attachment-service: Secure Document Management (port 8000) - Internal
// ---------------------------------------------------------------------------
resource attachmentService 'Microsoft.App/containerApps@2024-03-01' = {
  name: 'attachment-service'
  location: location
  properties: {
    managedEnvironmentId: managedEnvironmentId
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: { external: false, targetPort: 8000, transport: 'http', allowInsecure: true }
      registries: registryConfig
      secrets: concat(commonSecrets, appKeySecret(appKeys[?'attachment-service'] ?? ''))
    }
    template: {
      containers: [
        {
          name: 'attachment-service'
          image: attachmentServiceImage
          resources: { cpu: json('0.25'), memory: '0.5Gi' }
          // TICKET_SERVICE_URL comes from commonEnv.
          env: concat(commonEnv, appKeyEnv(appKeys[?'attachment-service'] ?? ''), clamavEnv)
        }
      ]
      scale: {
        minReplicas: minReplicas
        maxReplicas: 2
        rules: [
          {
            name: 'http-scaler'
            http: { metadata: { concurrentRequests: '20' } }
          }
        ]
      }
    }
  }
}

// ---------------------------------------------------------------------------
// 8. messaging-service: Real-Time Chat & Auditing (port 8000) - Internal
// ---------------------------------------------------------------------------
resource messagingService 'Microsoft.App/containerApps@2024-03-01' = {
  name: 'messaging-service'
  location: location
  properties: {
    managedEnvironmentId: managedEnvironmentId
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: { external: false, targetPort: 8000, transport: 'http', allowInsecure: true }
      registries: registryConfig
      secrets: concat(commonSecrets, appKeySecret(appKeys[?'messaging-service'] ?? ''))
    }
    template: {
      containers: [
        {
          name: 'messaging-service'
          image: messagingServiceImage
          resources: { cpu: json('0.25'), memory: '0.5Gi' }
          env: concat(commonEnv, appKeyEnv(appKeys[?'messaging-service'] ?? ''), [
            { name: 'DB_CONNECTION', value: 'mongodb' }
            { name: 'PASSPORT_CONNECTION', value: 'mysql' }
            { name: 'MONGODB_HOST', value: mongoHost }
            { name: 'MONGODB_PORT', value: '27017' }
            { name: 'MONGODB_DATABASE', value: 'messaging' }
            { name: 'MONGODB_URI', value: 'mongodb://${mongoHost}:27017/messaging' }
          ])
        }
      ]
      scale: {
        minReplicas: minReplicas
        maxReplicas: 2
        rules: [
          {
            name: 'http-scaler'
            http: { metadata: { concurrentRequests: '20' } }
          }
        ]
      }
    }
  }
}

// ---------------------------------------------------------------------------
// 9. notification-service: Event Dispatcher (port 8000) - Internal
// ---------------------------------------------------------------------------
resource notificationService 'Microsoft.App/containerApps@2024-03-01' = {
  name: 'notification-service'
  location: location
  properties: {
    managedEnvironmentId: managedEnvironmentId
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: { external: false, targetPort: 8000, transport: 'http', allowInsecure: true }
      registries: registryConfig
      secrets: concat(commonSecrets, appKeySecret(appKeys[?'notification-service'] ?? ''))
    }
    template: {
      containers: [
        {
          name: 'notification-service'
          image: notificationServiceImage
          resources: { cpu: json('0.25'), memory: '0.5Gi' }
          env: concat(commonEnv, appKeyEnv(appKeys[?'notification-service'] ?? ''))
        }
      ]
      scale: {
        minReplicas: minReplicas
        maxReplicas: 2
        rules: [
          {
            name: 'http-scaler'
            http: { metadata: { concurrentRequests: '20' } }
          }
        ]
      }
    }
  }
}

// ---------------------------------------------------------------------------
// 10. analytics-service: CSAT & Predictive Intelligence (port 8000) - Internal
// ---------------------------------------------------------------------------
resource analyticsService 'Microsoft.App/containerApps@2024-03-01' = {
  name: 'analytics-service'
  location: location
  properties: {
    managedEnvironmentId: managedEnvironmentId
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: { external: false, targetPort: 8000, transport: 'http', allowInsecure: true }
      registries: registryConfig
      secrets: concat(commonSecrets, appKeySecret(appKeys[?'analytics-service'] ?? ''))
    }
    template: {
      containers: [
        {
          name: 'analytics-service'
          image: analyticsServiceImage
          resources: { cpu: json('0.25'), memory: '0.5Gi' }
          env: concat(commonEnv, appKeyEnv(appKeys[?'analytics-service'] ?? ''))
        }
      ]
      scale: {
        minReplicas: minReplicas
        maxReplicas: 2
        rules: [
          {
            name: 'http-scaler'
            http: { metadata: { concurrentRequests: '20' } }
          }
        ]
      }
    }
  }
}

// ---------------------------------------------------------------------------
// 11. ai-service: AI Knowledge Base & Assistant (port 8000) - Internal
// ---------------------------------------------------------------------------
resource aiService 'Microsoft.App/containerApps@2024-03-01' = {
  name: 'ai-service'
  location: location
  properties: {
    managedEnvironmentId: managedEnvironmentId
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: { external: false, targetPort: 8000, transport: 'http', allowInsecure: true }
      registries: registryConfig
      secrets: concat(commonSecrets, appKeySecret(appKeys[?'ai-service'] ?? ''))
    }
    template: {
      containers: [
        {
          name: 'ai-service'
          image: aiServiceImage
          resources: { cpu: json('0.25'), memory: '0.5Gi' }
          env: concat(commonEnv, appKeyEnv(appKeys[?'ai-service'] ?? ''), clamavEnv)
        }
      ]
      scale: {
        minReplicas: minReplicas
        maxReplicas: 2
        rules: [
          {
            name: 'http-scaler'
            http: { metadata: { concurrentRequests: '20' } }
          }
        ]
      }
    }
  }
}

// ---------------------------------------------------------------------------
// 11b. clamav: ClamAV antivirus daemon (TCP 3310) - Internal
//      attachment-service and ai-service scan uploads here; without it uploads fail with
//      "Unable to verify file security". No data to persist: signatures re-download on start.
// ---------------------------------------------------------------------------
resource clamav 'Microsoft.App/containerApps@2024-03-01' = if (deployClamav) {
  name: 'clamav'
  location: location
  properties: {
    managedEnvironmentId: managedEnvironmentId
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: { external: false, targetPort: 3310, transport: 'tcp', exposedPort: 3310 }
    }
    template: {
      containers: [
        {
          name: 'clamav'
          image: clamavImage
          resources: { cpu: json('1.0'), memory: '2.0Gi' }
          probes: [
            {
              // freshclam + signature load takes a few minutes on a cold start.
              type: 'Startup'
              tcpSocket: { port: 3310 }
              initialDelaySeconds: 60
              periodSeconds: 30
              failureThreshold: 10
            }
          ]
        }
      ]
      scale: { minReplicas: clamavMinReplicas, maxReplicas: 1 }
    }
  }
}

// ---------------------------------------------------------------------------
// 12. customer-ticketing-web: Customer portal + customer edge (port 5005) - External (spec 0044)
//     Customers' only door. Never routed through auth-proxy. Proxies an allowlist straight to the
//     internal services below and marks its traffic X-Ticketing-Edge: customer.
// ---------------------------------------------------------------------------
resource customerPortal 'Microsoft.App/containerApps@2024-03-01' = {
  name: 'customer-ticketing-web'
  location: location
  properties: {
    managedEnvironmentId: managedEnvironmentId
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: {
        external: true
        targetPort: 5005
        transport: 'http'
        allowInsecure: false
        customDomains: empty(customerPortalHostname) ? [] : [
          {
            name: customerPortalHostname
            certificateId: empty(customerPortalCertificateId) ? null : customerPortalCertificateId
            bindingType: empty(customerPortalCertificateId) ? 'Disabled' : 'SniEnabled'
          }
        ]
      }
      registries: registryConfig
      secrets: registrySecret
    }
    template: {
      containers: [
        {
          name: 'customer-ticketing-web'
          image: customerPortalImage
          resources: { cpu: json('0.25'), memory: '0.5Gi' }
          env: [
            { name: 'CUSTOMER_SERVICE_URL', value: 'http://${customerService.properties.configuration.ingress.fqdn}' }
            { name: 'TICKET_SERVICE_URL', value: 'http://${ticketService.properties.configuration.ingress.fqdn}' }
            { name: 'ATTACHMENT_SERVICE_URL', value: 'http://${attachmentService.properties.configuration.ingress.fqdn}' }
            { name: 'MESSAGING_SERVICE_URL', value: 'http://${messagingService.properties.configuration.ingress.fqdn}' }
            { name: 'AI_SERVICE_URL', value: 'http://${aiService.properties.configuration.ingress.fqdn}' }
            { name: 'CONFIGURATION_SERVICE_URL', value: 'http://${configurationService.properties.configuration.ingress.fqdn}' }
            { name: 'ANALYTICS_SERVICE_URL', value: 'http://${analyticsService.properties.configuration.ingress.fqdn}' }
            { name: 'NOTIFICATION_SERVICE_URL', value: 'http://${notificationService.properties.configuration.ingress.fqdn}' }
          ]
        }
      ]
      scale: {
        minReplicas: minReplicas
        maxReplicas: 2
        rules: [
          {
            name: 'http-scaler'
            http: { metadata: { concurrentRequests: '20' } }
          }
        ]
      }
    }
  }
}

output ticketingWebFqdn string = ticketingWeb.properties.configuration.ingress.fqdn
output customerPortalFqdn string = customerPortal.properties.configuration.ingress.fqdn
output ticketingGatewayFqdn string = ticketingGateway.properties.configuration.ingress.fqdn
