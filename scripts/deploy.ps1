<#
.SYNOPSIS
Deploy and orchestrate capstone microservices and subgroup projects to Azure Container Apps.

Supports:
  - Multi-account Azure for Students ($100 credit) rotation
  - Subgroup self-service deployment (Mode 1: -Module prs, -Module cms, -Module ticketing)
  - True serverless scale-to-zero (-ScaleMode Serverless) or pre-warmed demo (-ScaleMode WarmDemo)
  - GHCR (free, no local builds) or ACR with local Docker build fallback (-RegistryMode ghcr|acr)
  - Fast gateway sync (-SyncProxy) to rewire front door in seconds

.EXAMPLE
  .\scripts\deploy.ps1 -Module core -ScaleMode Serverless
  .\scripts\deploy.ps1 -Module prs -ScaleMode Serverless
  .\scripts\deploy.ps1 -SyncProxy
  .\scripts\deploy.ps1 -SwitchAccount
#>
param(
    [ValidateSet("core", "stores", "auth", "serms", "ocr", "prs", "cms", "ticketing", "all")]
    [string[]]$Module = @("core"),

    [ValidateSet("ghcr", "acr")]
    [string]$RegistryMode = "ghcr",

    [ValidateSet("Serverless", "WarmDemo")]
    [string]$ScaleMode = "Serverless",

    [switch]$SwitchAccount,
    [switch]$UseDeviceCode,
    [switch]$SyncProxy,
    [switch]$SkipBuild,
    [switch]$DryRun,
    # Keep shared-mysql / shared-mongo data on Azure Files (opt-in; see stores.bicep).
    [switch]$PersistDatabases,

    [string]$ConfigFile = "",
    [string]$SecretsFile = "",
    [string]$RepoRoot = "C:\Projects",
    [string]$Sub = "",
    [string]$Resource = "",
    [string]$Location = "",
    [string]$EnvironmentName = "",
    [string]$ImageTag = "",
    [ValidatePattern('^[0-9a-f]{40}$')]
    [string]$CmsImageTag = "",
    [int]$MinReplicas = -1
)

$ErrorActionPreference = "Stop"
if (Test-Path variable:PSNativeCommandUseErrorActionPreference) {
    $PSNativeCommandUseErrorActionPreference = $false
}
$InfraRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path

# --------------------------------------------------------------------------
# 0. Pre-flight & Account Resolution
# --------------------------------------------------------------------------
if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
    if (Test-Path "C:\Program Files\Microsoft SDKs\Azure\CLI2\wbin\az.cmd") {
        $env:Path = "C:\Program Files\Microsoft SDKs\Azure\CLI2\wbin;$env:Path"
    } elseif (Test-Path "C:\Program Files (x86)\Microsoft SDKs\Azure\CLI2\wbin\az.cmd") {
        $env:Path = "C:\Program Files (x86)\Microsoft SDKs\Azure\CLI2\wbin;$env:Path"
    } else {
        throw "Azure CLI not found. Install from https://aka.ms/install-azure-cli"
    }
}

if ($SwitchAccount) {
    Write-Host "`n=== Azure Account Switch ===" -ForegroundColor Cyan
    if ($UseDeviceCode) {
        az login --use-device-code
    } else {
        az login
    }
}

$accountJson = $null
try {
    $accountJson = az account show -o json 2>$null
} catch {
    $accountJson = $null
}

if (-not $accountJson) {
    Write-Host "No active Azure login session. Starting az login..." -ForegroundColor Yellow
    if ($UseDeviceCode) { az login --use-device-code } else { az login }
    $accountJson = az account show -o json
}
$ctx = $accountJson | ConvertFrom-Json
if ([string]::IsNullOrWhiteSpace($Sub)) { $Sub = $ctx.id }
az account set --subscription $Sub
Write-Host "Active Subscription: $($ctx.name) ($($ctx.id))" -ForegroundColor Magenta
Write-Host "Account User:        $($ctx.user.name)" -ForegroundColor DarkGray

# --------------------------------------------------------------------------
# 1. Config & Secrets Ingestion
# --------------------------------------------------------------------------
if ([string]::IsNullOrWhiteSpace($ConfigFile)) {
    $ConfigFile = Join-Path $InfraRoot "config\deploy.config.json"
}
if (-not (Test-Path $ConfigFile)) {
    throw "Missing config file: $ConfigFile"
}
$cfg = Get-Content -Raw $ConfigFile | ConvertFrom-Json

if ([string]::IsNullOrWhiteSpace($SecretsFile)) {
    $SecretsFile = Join-Path $InfraRoot "secrets.prod.json"
}
if (-not (Test-Path $SecretsFile)) {
    throw "Missing $SecretsFile. Copy secrets.example.json -> secrets.prod.json and fill in values."
}
$secrets = Get-Content -Raw $SecretsFile | ConvertFrom-Json

# Derive default variables from config if not passed as CLI args
if ([string]::IsNullOrWhiteSpace($Resource))        { $Resource = if ($cfg.resourceGroup) { $cfg.resourceGroup } else { "rg-capstone" } }
if ([string]::IsNullOrWhiteSpace($Location))        { $Location = if ($cfg.location) { $cfg.location } else { "eastasia" } }
if ([string]::IsNullOrWhiteSpace($EnvironmentName)) { $EnvironmentName = if ($cfg.environmentName) { $cfg.environmentName } else { "capstone-env" } }
if ([string]::IsNullOrWhiteSpace($ImageTag))        { $ImageTag = if ($cfg.registry.imageTag) { $cfg.registry.imageTag } else { "latest" } }
if ($MinReplicas -lt 0) {
    $MinReplicas = if ($ScaleMode -eq "WarmDemo") { 1 } else { 0 }
}

# Auto-detect allowed regions from Azure Policy if restricted by student subscription
$policyLocations = az policy assignment list --query "[?name=='sys.regionrestriction'].parameters.listOfAllowedLocations.value[]" -o json 2>$null | ConvertFrom-Json
if ($policyLocations -and $policyLocations.Count -gt 0) {
    if ($policyLocations -notcontains $Location) {
        $preferred = @("eastasia", "southeastasia", "japaneast", "australiaeast", "centralindia", "malaysiawest")
        $matched = $preferred | Where-Object { $policyLocations -contains $_ } | Select-Object -First 1
        $chosen = if ($matched) { $matched } else { $policyLocations[0] }
        Write-Host "Notice: Subscription policy restricts regions. Adjusting location from '$Location' to '$chosen'." -ForegroundColor Yellow
        $Location = $chosen
    }
}

# Auto-register Azure resource providers if not registered
$providers = @("Microsoft.App", "Microsoft.ContainerRegistry", "Microsoft.OperationalInsights", "Microsoft.Storage")
foreach ($p in $providers) {
    $regState = (az provider show -n $p --query "registrationState" -o tsv 2>$null)
    if ($regState -ne "Registered") {
        Write-Host "Registering resource provider $p..." -ForegroundColor Yellow
        az provider register -n $p --output none
    }
}

# Determine module flags
$deployStores    = $false
$deployAuth      = $false
$deploySerms     = $false
$deployOcr       = $false
$deployPrs       = $false
$deployCms       = $false
$deployTicketing = $false

if ($Module -contains "all") {
    $deployStores = $deployAuth = $deploySerms = $deployOcr = $deployPrs = $deployCms = $deployTicketing = $true
} elseif ($Module -contains "core") {
    $deployStores = $deployAuth = $deploySerms = $deployOcr = $true
} else {
    if ($Module -contains "stores")    { $deployStores = $true }
    if ($Module -contains "auth")      { $deployAuth = $true }
    if ($Module -contains "serms")     { $deploySerms = $true }
    if ($Module -contains "ocr")       { $deployOcr = $true }
    if ($Module -contains "prs")       { $deployPrs = $true }
    if ($Module -contains "cms")       { $deployCms = $true }
    if ($Module -contains "ticketing") { $deployTicketing = $true }
}

Write-Host "`nTarget Profile: RG=$Resource | Env=$EnvironmentName | Loc=$Location | Mode=$ScaleMode (minReplicas=$MinReplicas)" -ForegroundColor Cyan
Write-Host "Active Modules: Stores=$deployStores | Auth=$deployAuth | SERMS=$deploySerms | OCR=$deployOcr | PRS=$deployPrs | CMS=$deployCms | TS=$deployTicketing" -ForegroundColor DarkCyan

if ($deployCms -and $RegistryMode -eq "ghcr" -and -not $CmsImageTag) {
    throw "CMS requires -CmsImageTag with the published CMS commit SHA."
}

if ($DryRun) {
    Write-Host "`n[DRY RUN] Configuration validated successfully. Exiting." -ForegroundColor Green
    return
}

# --------------------------------------------------------------------------
# Quick Path: -SyncProxy (Update auth-proxy upstream URLs only)
# --------------------------------------------------------------------------
if ($SyncProxy) {
    Write-Host "`n[SyncProxy] Updating auth-proxy upstream routing rules..." -ForegroundColor Green
    $subgroups = $cfg.subgroups
    az containerapp update -n "auth-proxy" -g $Resource --set-env-vars `
        "PRS_WEB_URL=$(if ($subgroups.prs.webUrl) { $subgroups.prs.webUrl } else { 'http://127.0.0.1:59999' })" `
        "PRS_API_URL=$(if ($subgroups.prs.apiUrl) { $subgroups.prs.apiUrl } else { 'http://127.0.0.1:59999' })" `
        "CMS_WEB_URL=$(if ($subgroups.cms.webUrl) { $subgroups.cms.webUrl } else { 'http://127.0.0.1:59999' })" `
        "CMS_VENDOR_URL=$(if ($subgroups.cms.vendorUrl) { $subgroups.cms.vendorUrl } else { 'http://127.0.0.1:59999' })" `
        "CMS_CONTRACT_URL=$(if ($subgroups.cms.contractUrl) { $subgroups.cms.contractUrl } else { 'http://127.0.0.1:59999' })" `
        "CMS_SEARCH_URL=$(if ($subgroups.cms.searchUrl) { $subgroups.cms.searchUrl } else { 'http://127.0.0.1:59999' })" `
        "CMS_NOTIFICATION_URL=$(if ($subgroups.cms.notificationUrl) { $subgroups.cms.notificationUrl } else { 'http://127.0.0.1:59999' })" `
        "CMS_AI_URL=$(if ($subgroups.cms.aiUrl) { $subgroups.cms.aiUrl } else { 'http://127.0.0.1:59999' })" `
        "CMS_ANALYTICS_URL=$(if ($subgroups.cms.analyticsUrl) { $subgroups.cms.analyticsUrl } else { 'http://127.0.0.1:59999' })" `
        "TICKETING_WEB_URL=$(if ($subgroups.ticketing.webUrl) { $subgroups.ticketing.webUrl } else { 'http://127.0.0.1:59999' })" `
        "TICKETING_GATEWAY_URL=$(if ($subgroups.ticketing.gatewayUrl) { $subgroups.ticketing.gatewayUrl } else { 'http://127.0.0.1:59999' })" `
        --output none
    if ($LASTEXITCODE -ne 0) { throw "SyncProxy failed." }
    Write-Host "[SyncProxy] auth-proxy upstream routes re-synchronized successfully!" -ForegroundColor Green
    return
}

# --------------------------------------------------------------------------
# 2. Deploy Core Infrastructure (main.bicep)
# --------------------------------------------------------------------------
$deployAcr = ($RegistryMode -eq "acr")
$coreDeploy = $null
$envExists = $false
try {
    $envCheck = az containerapp env show --name $EnvironmentName --resource-group $Resource --query id -o tsv 2>$null
    if ($envCheck) { $envExists = $true }
} catch {
    $envExists = $false
}

if ($envExists) {
    Write-Host "`n[1/4] Found existing Container Apps environment '$EnvironmentName' in '$Resource'..." -ForegroundColor Green
    $Location = az containerapp env show --name $EnvironmentName --resource-group $Resource --query location -o tsv 2>$null
} else {
    Write-Host "`n[1/4] Core infrastructure (Resource Group + Environment + Storage)..." -ForegroundColor Green
    az group create --name $Resource --location $Location --output none

    $coreDeploy = az deployment group create `
        --resource-group $Resource `
        --name "capstone-core-infra" `
        --template-file (Join-Path $InfraRoot "infra\main.bicep") `
        --parameters location=$Location environmentName=$EnvironmentName deployAcr=$deployAcr `
        --query "properties.outputs" -o json | ConvertFrom-Json

    if ($LASTEXITCODE -ne 0) { throw "Core infra deployment failed." }
}

# If deploying CMS without auth, ensure data stores are enabled if missing
if ($deployCms -and -not $deployAuth) {
    $storesApp = az containerapp list --resource-group $Resource --query "[?name=='shared-mysql'].id" -o tsv 2>$null
    if (-not $storesApp) {
        Write-Host "Enabling shared data stores (MySQL, Redis, Postgres, MongoDB) for CMS..." -ForegroundColor Cyan
        $deployStores = $true
    }
}

$acrName = if ($coreDeploy.acrName) { $coreDeploy.acrName.value } else { "" }
if ($RegistryMode -eq "acr") {
    $regServer = "$acrName.azurecr.io"
    $regUser   = (az acr credential show --name $acrName --query "username" -o tsv)
    $regPass   = (az acr credential show --name $acrName --query "passwords[0].value" -o tsv)

    if ($SkipBuild) {
        Write-Host "`n[2/4] -SkipBuild passed. Reusing existing images in $regServer." -ForegroundColor Green
    } else {
        Write-Host "`n[2/4] Building & pushing container images locally to $regServer..." -ForegroundColor Yellow
        if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
            throw "Docker Desktop not found or not running. Please start Docker Desktop to use ACR build mode."
        }
        az acr login --name $acrName
        if ($LASTEXITCODE -ne 0) { throw "az acr login failed." }

        $authProxyFqdn = "auth-proxy.$EnvironmentName.$Location.azurecontainerapps.io"
        $builds = @()
        if ($deployStores) {
            $builds += @{ Name = "$regServer/mysql-init:$ImageTag"; Ctx = (Join-Path $InfraRoot "containers\mysql"); Dockerfile = "Dockerfile"; Args = @() }
        }
        if ($deploySerms) {
            $builds += @(
                @{ Name = "$regServer/serms-api:$ImageTag"; Ctx = "$RepoRoot\smart-expense-management-system\apps\api"; Dockerfile = "Dockerfile"; Args = @() },
                @{ Name = "$regServer/serms-web:$ImageTag"; Ctx = "$RepoRoot\smart-expense-management-system\apps\web"; Dockerfile = "Dockerfile.prod"; Args = @("VITE_AUTH_MODULE_URL=/", "VITE_API_BASE_URL=") }
            )
        }
        if ($deployAuth) {
            $builds += @(
                @{ Name = "$regServer/auth-api:$ImageTag";   Ctx = "$RepoRoot\capstone-auth-module\auth-service";   Dockerfile = "Dockerfile";          Args = @() },
                @{ Name = "$regServer/auth-web:$ImageTag";   Ctx = "$RepoRoot\capstone-auth-module\web-interface";  Dockerfile = "Dockerfile";          Args = @() },
                @{ Name = "$regServer/auth-proxy:$ImageTag"; Ctx = "$RepoRoot\capstone-auth-module";               Dockerfile = "deploy\nginx.Dockerfile"; Args = @() }
            )
        }
        if ($deployOcr) {
            $builds += @(
                @{ Name = "$regServer/ocr-api:$ImageTag"; Ctx = "$RepoRoot\ocr-pipeline"; Dockerfile = "Dockerfile"; Args = @() }
            )
        }

        $n = 0
        foreach ($b in $builds) {
            $n++
            Write-Host "  ($n/$($builds.Count)) docker build $($b.Dockerfile) -> $($b.Name)" -ForegroundColor Yellow
            $df = Join-Path $b.Ctx $b.Dockerfile
            $bargs = @("build", "-f", $df, "-t", $b.Name)
            foreach ($a in $b.Args) { $bargs += @("--build-arg", $a) }
            $bargs += $b.Ctx
            docker @bargs
            if ($LASTEXITCODE -ne 0) { throw "Docker build failed for $($b.Name)" }

            Write-Host "  pushing $($b.Name)..." -ForegroundColor DarkGray
            docker push $b.Name
            if ($LASTEXITCODE -ne 0) { throw "Docker push failed for $($b.Name)" }
        }
    }
} else {
    $regServer = $cfg.registry.ghcrOrg
    $regUser   = if ($secrets.ghcrUsername) { $secrets.ghcrUsername } else { "" }
    $regPass   = if ($secrets.ghcrToken) { $secrets.ghcrToken } else { "" }
    Write-Host "`n[2/4] Pulling pre-built images from $regServer (zero build time, zero local upload)." -ForegroundColor Green
}

# --------------------------------------------------------------------------
# 3. Deploy Container Apps (apps.bicep)
# --------------------------------------------------------------------------
Write-Host "`n[3/4] Deploying Container Apps (Module: $($Module -join ',')) with minReplicas=$MinReplicas..." -ForegroundColor Green

$allParams = [ordered]@{}
$allParams["location"]        = $Location
$allParams["environmentName"] = $EnvironmentName
$allParams["imageTag"]        = $ImageTag
if ($CmsImageTag) { $allParams["cmsImageTag"] = $CmsImageTag }
$allParams["minReplicas"]     = $MinReplicas
$allParams["registryMode"]    = $RegistryMode
$allParams["registryServer"]  = $regServer
$allParams["registryUser"]    = $regUser
$allParams["registryPassword"]= $regPass
$allParams["acrName"]         = $acrName

# Module switches
$allParams["deployStores"]    = $deployStores
$allParams["deployAuth"]      = $deployAuth
$allParams["deploySerms"]     = $deploySerms
$allParams["deployOcr"]       = $deployOcr
$allParams["deployPrs"]       = $deployPrs
$allParams["deployCms"]       = $deployCms
$allParams["deployTicketing"] = $deployTicketing

# Database persistence is opt-in. Once shared-mysql already runs on its Azure Files volume, keep it on
# even without the switch: dropping the volume would make the database come back empty.
$persistDb = [bool]$PersistDatabases
if ($deployStores -and -not $persistDb) {
    $mountedVolumes = az containerapp show -n "shared-mysql" -g $Resource --query "length(properties.template.volumes[?name=='mysql-data'] || ``[]``)" -o tsv 2>$null
    if ($mountedVolumes -and [int]$mountedVolumes -gt 0) {
        $persistDb = $true
        Write-Host "  shared-mysql already uses its Azure Files volume; keeping database persistence on." -ForegroundColor DarkGray
    }
}
$allParams["persistDatabases"] = $persistDb

# Single-module deployments reuse the shared data stores in the existing managed environment.
if (-not $deployStores -and ($deployAuth -or $deploySerms -or $deployOcr -or $deployPrs -or $deployCms -or $deployTicketing)) {
    $allParams["externalMysqlHost"]    = "shared-mysql"
    $allParams["externalRedisHost"]    = "shared-redis"
    $allParams["externalPostgresHost"] = "shared-postgres"
    $allParams["externalMongoHost"]    = "shared-mongo"
}

# External Subgroup URLs from config (avoid $sub which collides with [string]$Sub param)
$subgroups = $cfg.subgroups
$allParams["externalSermsWebUrl"]          = if ($subgroups.serms.webUrl) { $subgroups.serms.webUrl } else { "" }
$allParams["externalSermsApiUrl"]          = if ($subgroups.serms.apiUrl) { $subgroups.serms.apiUrl } else { "" }
$allParams["externalPrsWebUrl"]            = if ($subgroups.prs.webUrl) { $subgroups.prs.webUrl } else { "" }
$allParams["externalPrsApiUrl"]            = if ($subgroups.prs.apiUrl) { $subgroups.prs.apiUrl } else { "" }
$allParams["externalCmsWebUrl"]            = if ($subgroups.cms.webUrl) { $subgroups.cms.webUrl } else { "" }
$allParams["externalCmsVendorUrl"]         = if ($subgroups.cms.vendorUrl) { $subgroups.cms.vendorUrl } else { "" }
$allParams["externalCmsContractUrl"]       = if ($subgroups.cms.contractUrl) { $subgroups.cms.contractUrl } else { "" }
$allParams["externalCmsSearchUrl"]         = if ($subgroups.cms.searchUrl) { $subgroups.cms.searchUrl } else { "" }
$allParams["externalCmsNotificationUrl"]   = if ($subgroups.cms.notificationUrl) { $subgroups.cms.notificationUrl } else { "" }
$allParams["externalCmsAiUrl"]             = if ($subgroups.cms.aiUrl) { $subgroups.cms.aiUrl } else { "" }
$allParams["externalCmsAnalyticsUrl"]      = if ($subgroups.cms.analyticsUrl) { $subgroups.cms.analyticsUrl } else { "" }
$allParams["externalTicketingWebUrl"]      = if ($subgroups.ticketing.webUrl) { $subgroups.ticketing.webUrl } else { "" }
$allParams["externalTicketingGatewayUrl"]  = if ($subgroups.ticketing.gatewayUrl) { $subgroups.ticketing.gatewayUrl } else { "" }

# Third party configs
$ext = $cfg.externalServices
$allParams["supabaseUrl"]                              = if ($ext.supabaseUrl) { $ext.supabaseUrl } else { "" }
$allParams["supabaseBucket"]                           = if ($ext.supabaseBucket) { $ext.supabaseBucket } else { "" }
$allParams["supabaseRegion"]                           = if ($ext.supabaseRegion) { $ext.supabaseRegion } else { "" }
$allParams["supabaseEndpoint"]                         = if ($ext.supabaseEndpoint) { $ext.supabaseEndpoint } else { "" }
$allParams["geminiModel"]                              = if ($ext.geminiModel) { $ext.geminiModel } else { "gemini-3.5-flash-lite" }
$allParams["brevoBaseUrl"]                             = if ($ext.brevoBaseUrl) { $ext.brevoBaseUrl } else { "https://api.brevo.com/v3" }
$allParams["brevoWebhookHeader"]                       = if ($ext.brevoWebhookHeader) { $ext.brevoWebhookHeader } else { "X-Brevo-Webhook-Secret" }
$allParams["frontendUrl"]                              = if ($ext.frontendUrl) { $ext.frontendUrl } else { "https://sbsi.tech" }

# Preserve any custom domain + managed certificate already bound to auth-proxy
if ($deployAuth) {
    $existingDomains = az containerapp hostname list -n "auth-proxy" -g $Resource -o json 2>$null | ConvertFrom-Json
    if ($existingDomains -and $existingDomains.Count -gt 0) {
        $allParams["customDomainHostname"]      = $existingDomains[0].name
        $allParams["customDomainCertificateId"] = $existingDomains[0].certificateId
    }
}
$allParams["mailMailer"]                               = if ($ext.mailMailer) { $ext.mailMailer } else { "log" }
$allParams["mailFromAddress"]                          = if ($ext.mailFromAddress) { $ext.mailFromAddress } else { "noreply@sbsi.tech" }
$allParams["mailFromName"]                             = if ($ext.mailFromName) { $ext.mailFromName } else { "SBSI" }
$allParams["sermsMailMailer"]                          = if ($ext.sermsMailMailer) { $ext.sermsMailMailer } else { "smtp" }
$allParams["sermsMailHost"]                            = if ($ext.sermsMailHost) { $ext.sermsMailHost } else { "smtp-relay.brevo.com" }
$allParams["sermsMailPort"]                            = if ($ext.sermsMailPort) { [string]$ext.sermsMailPort } else { "587" }
$allParams["sermsMailFromName"]                        = if ($ext.sermsMailFromName) { $ext.sermsMailFromName } else { "SBSI SERMS" }
$allParams["emailNotificationsProvider"]               = if ($ext.emailNotificationsProvider) { $ext.emailNotificationsProvider } else { "brevo" }
$allParams["brevoTemplateWelcome"]                    = if ($ext.brevoTemplateWelcomeTempPassword) { [string]$ext.brevoTemplateWelcomeTempPassword } else { "4" }
$allParams["brevoTemplateReset"]                      = if ($ext.brevoTemplatePasswordReset) { [string]$ext.brevoTemplatePasswordReset } else { "5" }
$allParams["brevoTemplateVerify"]                     = if ($ext.brevoTemplateEmailVerification) { [string]$ext.brevoTemplateEmailVerification } else { "6" }
$allParams["brevoTemplateChanged"]                    = if ($ext.brevoTemplatePasswordChangedConfirmation) { [string]$ext.brevoTemplatePasswordChangedConfirmation } else { "7" }

# Ticketing customer portal (spec 0044): custom domain and customer token enforcement come from config.
$tsCfg = $cfg.subgroups.ticketing
$allParams["customerPortalHostname"]      = if ($tsCfg -and $tsCfg.customerPortalHostname) { [string]$tsCfg.customerPortalHostname } else { "" }
$allParams["customerPortalCertificateId"] = if ($tsCfg -and $tsCfg.customerPortalCertificateId) { [string]$tsCfg.customerPortalCertificateId } else { "" }
# No certificate id in config (it embeds the subscription id, so it stays out of this public repo and
# changes on every account rotation): look up the environment's managed certificate for the hostname.
if ($allParams["customerPortalHostname"] -and -not $allParams["customerPortalCertificateId"]) {
    $certId = az containerapp env certificate list -g $Resource -n $EnvironmentName --managed-certificates-only `
        --query "[?properties.subjectName=='$($allParams["customerPortalHostname"])' && properties.provisioningState=='Succeeded'].id | [0]" -o tsv 2>$null
    if ($certId) {
        $allParams["customerPortalCertificateId"] = $certId.Trim()
        Write-Host "  Customer portal certificate found for $($allParams["customerPortalHostname"])." -ForegroundColor DarkGray
    } else {
        Write-Host "  No managed certificate for $($allParams["customerPortalHostname"]) yet; the hostname is added without HTTPS binding. Bind it, then redeploy." -ForegroundColor Yellow
    }
}
$allParams["ticketingEdgeEnforce"]        = [bool]($tsCfg -and $tsCfg.edgeEnforce)

# Ingest secrets (skip ghcrUsername/ghcrToken which are already mapped to registryUser/registryPassword)
foreach ($p in $secrets.PSObject.Properties) {
    if (-not $p.Name.StartsWith('//') -and $p.Name -notin @('ghcrUsername', 'ghcrToken')) {
        $allParams[$p.Name] = $p.Value
    }
}

# Ticketing images (c5a5515+) refuse to start without a stable APP_KEY per backend service. Stop here
# instead of deploying services that crash on boot. Values are never printed, only missing names.
if ($deployTicketing) {
    $tsServices = @('ticket-service', 'employee-service', 'customer-service', 'configuration-service',
        'attachment-service', 'messaging-service', 'notification-service', 'analytics-service', 'ai-service')
    $tsKeys = $secrets.ticketingAppKeys
    $missingKeys = @($tsServices | Where-Object { -not $tsKeys -or [string]::IsNullOrWhiteSpace([string]$tsKeys.$_) })
    if ($missingKeys.Count -gt 0) {
        throw "secrets.prod.json is missing ticketingAppKeys for: $($missingKeys -join ', '). Copy the live values (az containerapp secret show -g $Resource -n <app> --secret-names app-key) or generate new ones (php artisan key:generate --show)."
    }
}

$inner = @{}
foreach ($k in $allParams.Keys) { $inner[$k] = @{ value = $allParams[$k] } }
$paramFile = [IO.Path]::GetTempFileName()
try {
    @{ parameters = $inner } | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $paramFile -Encoding utf8

    $appsDeploy = az deployment group create `
        --resource-group $Resource `
        --name "capstone-apps-deploy" `
        --template-file (Join-Path $InfraRoot "infra\apps.bicep") `
        --parameters "@$paramFile" `
        --query "properties.outputs" -o json | ConvertFrom-Json

    if ($LASTEXITCODE -ne 0) { throw "Container apps deployment failed." }
} finally {
    Remove-Item -LiteralPath $paramFile -Force
}


# --------------------------------------------------------------------------
# 5. Extract FQDNs & Update Subgroups Registry
# --------------------------------------------------------------------------
Write-Host "`n[4/4] Verifying and recording deployed endpoints..." -ForegroundColor Green

$fqdns = @{}
if ($deployAuth -and $appsDeploy.authProxyFqdn) {
    $fqdns["authProxy"] = "https://$($appsDeploy.authProxyFqdn.value)"
    $fqdns["authWeb"]   = "http://$($appsDeploy.authWebFqdn.value)"
    $fqdns["authApi"]   = "http://$($appsDeploy.authApiFqdn.value)"
}
if ($deploySerms -and $appsDeploy.sermsWebFqdn) {
    $fqdns["sermsWeb"] = "http://$($appsDeploy.sermsWebFqdn.value)"
    $fqdns["sermsApi"] = "http://$($appsDeploy.sermsApiFqdn.value)"
    if (-not $cfg.subgroups.PSObject.Properties['serms']) {
        $cfg.subgroups | Add-Member -NotePropertyName 'serms' -NotePropertyValue ([pscustomobject]@{}) -Force
    }
    $cfg.subgroups.serms | Add-Member -NotePropertyName 'webUrl' -NotePropertyValue $fqdns["sermsWeb"] -Force
    $cfg.subgroups.serms | Add-Member -NotePropertyName 'apiUrl' -NotePropertyValue $fqdns["sermsApi"] -Force
}
if ($deployPrs -and $appsDeploy.prsWebFqdn) {
    $fqdns["prsWeb"] = "http://$($appsDeploy.prsWebFqdn.value)"
    $fqdns["prsApi"] = "http://$($appsDeploy.prsApiFqdn.value)"
    if (-not $cfg.subgroups.PSObject.Properties['prs']) {
        $cfg.subgroups | Add-Member -NotePropertyName 'prs' -NotePropertyValue ([pscustomobject]@{}) -Force
    }
    $cfg.subgroups.prs | Add-Member -NotePropertyName 'webUrl' -NotePropertyValue $fqdns["prsWeb"] -Force
    $cfg.subgroups.prs | Add-Member -NotePropertyName 'apiUrl' -NotePropertyValue $fqdns["prsApi"] -Force
}
if ($deployCms -and $appsDeploy.cmsWebFqdn) {
    $webFqdn = $appsDeploy.cmsWebFqdn.value
    $unifiedUrl = "https://$webFqdn"
    $fqdns["cmsUnifiedGateway"] = $unifiedUrl
    if (-not $cfg.subgroups.PSObject.Properties['cms']) {
        $cfg.subgroups | Add-Member -NotePropertyName 'cms' -NotePropertyValue ([pscustomobject]@{}) -Force
    }
    $cfg.subgroups.cms | Add-Member -NotePropertyName 'mode' -NotePropertyValue 'external' -Force
    $cfg.subgroups.cms | Add-Member -NotePropertyName 'webUrl' -NotePropertyValue $unifiedUrl -Force
    $cfg.subgroups.cms | Add-Member -NotePropertyName 'vendorUrl' -NotePropertyValue $unifiedUrl -Force
    $cfg.subgroups.cms | Add-Member -NotePropertyName 'contractUrl' -NotePropertyValue $unifiedUrl -Force
    $cfg.subgroups.cms | Add-Member -NotePropertyName 'searchUrl' -NotePropertyValue $unifiedUrl -Force
    $cfg.subgroups.cms | Add-Member -NotePropertyName 'notificationUrl' -NotePropertyValue $unifiedUrl -Force
    $cfg.subgroups.cms | Add-Member -NotePropertyName 'aiUrl' -NotePropertyValue $unifiedUrl -Force
    $cfg.subgroups.cms | Add-Member -NotePropertyName 'analyticsUrl' -NotePropertyValue $unifiedUrl -Force
}
if ($deployTicketing -and $appsDeploy.ticketingWebFqdn) {
    $fqdns["ticketingWeb"] = "http://$($appsDeploy.ticketingWebFqdn.value)"
    if (-not $cfg.subgroups.PSObject.Properties['ticketing']) {
        $cfg.subgroups | Add-Member -NotePropertyName 'ticketing' -NotePropertyValue ([pscustomobject]@{}) -Force
    }
    $cfg.subgroups.ticketing | Add-Member -NotePropertyName 'webUrl' -NotePropertyValue $fqdns["ticketingWeb"] -Force
}
if ($deployTicketing -and $appsDeploy.customerPortalFqdn -and $appsDeploy.customerPortalFqdn.value) {
    # Spec 0044: the customer portal is NOT routed through auth-proxy; it has its own public address.
    $fqdns["customerPortal"] = "https://$($appsDeploy.customerPortalFqdn.value)"
    $cfg.subgroups.ticketing | Add-Member -NotePropertyName 'customerPortalUrl' -NotePropertyValue $fqdns["customerPortal"] -Force
}

# Save updated config
$cfg | ConvertTo-Json -Depth 6 | Set-Content -Path $ConfigFile -Encoding utf8

Write-Host "`n=== DEPLOYMENT COMPLETED ===" -ForegroundColor Green
if ($fqdns.authProxy) {
    Write-Host "Front Door Gateway (Single URL) : $($fqdns.authProxy)" -ForegroundColor Cyan
    Write-Host "  - SERMS Module               : $($fqdns.authProxy)/serms"
    Write-Host "  - Auth Administration        : $($fqdns.authProxy)"
    Write-Host "  - PRS Module                 : $($fqdns.authProxy)/prs"
    Write-Host "  - CMS Module                 : $($fqdns.authProxy)/cms"
    Write-Host "  - Ticketing Module           : $($fqdns.authProxy)/ticketing"
    if ($fqdns.customerPortal) {
        Write-Host "Customer Portal (separate URL, never via auth-proxy): $($fqdns.customerPortal)" -ForegroundColor Cyan
    }
} else {
    Write-Host "Subgroup Deployed Successfully!" -ForegroundColor Green
    foreach ($k in $fqdns.Keys) {
        Write-Host "  - $k : $($fqdns[$k])"
    }
    Write-Host "`nTo link these endpoints to the primary front door, commit config/deploy.config.json"
    Write-Host "and run: .\scripts\deploy.ps1 -SyncProxy" -ForegroundColor Yellow
}
Write-Host "`nUseful commands:" -ForegroundColor DarkGray
Write-Host "  Switch account : .\scripts\deploy.ps1 -SwitchAccount"
Write-Host "  Scale to zero  : .\scripts\scale.ps1 -Mode Serverless"
Write-Host "  Warm for demo  : .\scripts\scale.ps1 -Mode WarmDemo"
Write-Host "  Hibernate all  : .\scripts\scale.ps1 -Mode SleepAll"
Write-Host "  Teardown       : .\scripts\teardown.ps1 -Resource $Resource"
