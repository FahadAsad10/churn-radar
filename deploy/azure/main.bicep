// Churn Radar on Azure (built for Azure for Students: no credit card).
// One free-tier Linux VM runs the Docker image behind Caddy (automatic HTTPS), with
// Azure Monitor: logs and performance counters into Log Analytics, an Application Insights
// availability test from outside, email alerts, a monitoring workbook, and an optional
// GitHub OIDC identity for keyless redeploys.

@description('Email for alerts')
param alertEmail string

@description('Free for 12 months on Azure for Students: 750 hours each of B1s and B2ats_v2')
@allowed(['Standard_B2ats_v2', 'Standard_B1s'])
param vmSize string = 'Standard_B2ats_v2'

param location string = resourceGroup().location
param name string = 'churn-radar'

@description('DNS label: the app is served at https://<label>.<region>.cloudapp.azure.com')
param dnsLabel string = 'churn-radar-${take(uniqueString(resourceGroup().id), 6)}'

param repoUrl string = 'https://github.com/FahadAsad10/churn-radar.git'
param branch string = 'main'

@description('owner/name allowed to redeploy from GitHub Actions (OIDC). Empty disables it.')
param gitHubRepo string = 'FahadAsad10/churn-radar'

@description('How often the outside availability test runs, in seconds')
@allowed([300, 600, 900])
param availabilityFrequency int = 900

param adminUsername string = 'azureuser'

@secure()
@description('Not used to log in (no SSH port is open); Azure requires one. Random by default.')
param adminPassword string = 'Cr1!${newGuid()}'

var fqdn = '${dnsLabel}.${location}.cloudapp.azure.com'
var siteUrl = 'https://${fqdn}'
var tags = { app: name }

// ---------- Network: only 80 and 443 open, no SSH ----------
resource nsg 'Microsoft.Network/networkSecurityGroups@2024-05-01' = {
  name: '${name}-nsg'
  location: location
  tags: tags
  properties: {
    securityRules: [
      {
        name: 'web'
        properties: {
          priority: 100
          direction: 'Inbound'
          access: 'Allow'
          protocol: 'Tcp'
          sourceAddressPrefix: '*'
          sourcePortRange: '*'
          destinationAddressPrefix: '*'
          destinationPortRanges: ['80', '443']
        }
      }
    ]
  }
}

resource vnet 'Microsoft.Network/virtualNetworks@2024-05-01' = {
  name: '${name}-vnet'
  location: location
  tags: tags
  properties: {
    addressSpace: { addressPrefixes: ['10.20.0.0/16'] }
    subnets: [
      { name: 'app', properties: { addressPrefix: '10.20.1.0/24', networkSecurityGroup: { id: nsg.id } } }
    ]
  }
}

resource ip 'Microsoft.Network/publicIPAddresses@2024-05-01' = {
  name: '${name}-ip'
  location: location
  tags: tags
  sku: { name: 'Standard' }
  properties: {
    publicIPAllocationMethod: 'Static'
    dnsSettings: { domainNameLabel: dnsLabel }
  }
}

resource nic 'Microsoft.Network/networkInterfaces@2024-05-01' = {
  name: '${name}-nic'
  location: location
  tags: tags
  properties: {
    ipConfigurations: [
      {
        name: 'ipconfig'
        properties: {
          subnet: { id: vnet.properties.subnets[0].id }
          publicIPAddress: { id: ip.id }
          privateIPAllocationMethod: 'Dynamic'
        }
      }
    ]
  }
}

// ---------- The server ----------
var cloudInit = '''
#cloud-config
package_update: true
packages: [docker.io, docker-buildx, git, curl, cron]
write_files:
  - path: /etc/churn-radar.env
    content: |
      REPO_URL=__REPO__
      BRANCH=__BRANCH__
      SITE_HOST=__FQDN__
runcmd:
  - [bash, -c, "fallocate -l 2G /swapfile && chmod 600 /swapfile && mkswap /swapfile && swapon /swapfile && echo '/swapfile none swap defaults 0 0' >> /etc/fstab"]
  - [systemctl, enable, --now, docker]
  - [git, clone, --depth, "1", -b, __BRANCH__, __REPO__, /opt/churn-radar]
  - [bash, /opt/churn-radar/deploy/azure/run.sh]
  - [bash, -c, "cp /opt/churn-radar/deploy/azure/watchdog.sh /usr/local/bin/churn-radar-watchdog && echo '* * * * * root /usr/local/bin/churn-radar-watchdog' > /etc/cron.d/churn-radar-watchdog"]
'''

resource vm 'Microsoft.Compute/virtualMachines@2024-07-01' = {
  name: name
  location: location
  tags: tags
  identity: { type: 'SystemAssigned' } // used by the Azure Monitor Agent
  properties: {
    hardwareProfile: { vmSize: vmSize }
    osProfile: {
      computerName: name
      adminUsername: adminUsername
      adminPassword: adminPassword
      customData: base64(replace(replace(replace(cloudInit, '__REPO__', repoUrl), '__BRANCH__', branch), '__FQDN__', fqdn))
      linuxConfiguration: { disablePasswordAuthentication: false, provisionVMAgent: true }
    }
    storageProfile: {
      imageReference: { publisher: 'Canonical', offer: 'ubuntu-24_04-lts', sku: 'server', version: 'latest' }
      osDisk: { createOption: 'FromImage', diskSizeGB: 30, managedDisk: { storageAccountType: 'StandardSSD_LRS' }, deleteOption: 'Delete' }
    }
    networkProfile: { networkInterfaces: [{ id: nic.id, properties: { deleteOption: 'Delete' } }] }
    diagnosticsProfile: { bootDiagnostics: { enabled: true } } // serial console, managed storage
  }
}

// ---------- Logs and metrics ----------
resource workspace 'Microsoft.OperationalInsights/workspaces@2023-09-01' = {
  name: '${name}-logs'
  location: location
  tags: tags
  properties: {
    sku: { name: 'PerGB2018' }
    retentionInDays: 30
    workspaceCapping: { dailyQuotaGb: json('0.15') } // hard cap, stays inside the 5 GB/month free allowance
  }
}

resource appInsights 'Microsoft.Insights/components@2020-02-02' = {
  name: '${name}-insights'
  location: location
  tags: tags
  kind: 'web'
  properties: { Application_Type: 'web', WorkspaceResourceId: workspace.id }
}

resource dcr 'Microsoft.Insights/dataCollectionRules@2023-03-11' = {
  name: '${name}-dcr'
  location: location
  tags: tags
  kind: 'Linux'
  properties: {
    dataSources: {
      syslog: [
        {
          name: 'app'
          streams: ['Microsoft-Syslog']
          facilityNames: ['daemon']
          logLevels: ['Info', 'Notice', 'Warning', 'Error', 'Critical', 'Alert', 'Emergency']
        }
      ]
      performanceCounters: [
        {
          name: 'perf'
          streams: ['Microsoft-Perf']
          samplingFrequencyInSeconds: 60
          counterSpecifiers: ['Processor(*)\\% Processor Time', 'Memory(*)\\% Used Memory', 'Logical Disk(*)\\% Used Space']
        }
      ]
    }
    destinations: { logAnalytics: [{ name: 'ws', workspaceResourceId: workspace.id }] }
    dataFlows: [{ streams: ['Microsoft-Syslog', 'Microsoft-Perf'], destinations: ['ws'] }]
  }
}

resource ama 'Microsoft.Compute/virtualMachines/extensions@2024-07-01' = {
  parent: vm
  name: 'AzureMonitorLinuxAgent'
  location: location
  properties: {
    publisher: 'Microsoft.Azure.Monitor'
    type: 'AzureMonitorLinuxAgent'
    typeHandlerVersion: '1.0'
    autoUpgradeMinorVersion: true
    enableAutomaticUpgrade: true
  }
}

resource dcrLink 'Microsoft.Insights/dataCollectionRuleAssociations@2023-03-11' = {
  name: '${name}-dcr-link'
  scope: vm
  properties: { dataCollectionRuleId: dcr.id }
  dependsOn: [ama]
}

// ---------- Outside-in availability test ----------
resource webTest 'Microsoft.Insights/webtests@2022-06-15' = {
  name: '${name}-health'
  location: location
  tags: union(tags, { 'hidden-link:${appInsights.id}': 'Resource' })
  kind: 'standard'
  properties: {
    SyntheticMonitorId: '${name}-health'
    Name: 'Health check over HTTPS'
    Kind: 'standard'
    Enabled: true
    Frequency: availabilityFrequency
    Timeout: 30
    RetryEnabled: true
    Locations: [{ Id: 'emea-nl-ams-azr' }]
    Request: { RequestUrl: '${siteUrl}/_stcore/health', HttpVerb: 'GET', ParseDependentRequests: false }
    ValidationRules: {
      ExpectedHttpStatusCode: 200
      SSLCheck: true
      SSLCertRemainingLifetimeCheck: 7
      ContentValidation: { ContentMatch: 'ok', IgnoreCase: true, PassIfTextFound: true }
    }
  }
  dependsOn: [vm]
}

// ---------- Alerts ----------
resource actionGroup 'Microsoft.Insights/actionGroups@2023-01-01' = {
  name: '${name}-alerts'
  location: 'global'
  tags: tags
  properties: {
    groupShortName: 'churnradar'
    enabled: true
    emailReceivers: [{ name: 'owner', emailAddress: alertEmail, useCommonAlertSchema: true }]
  }
}

var vmMetricAlerts = [
  { name: 'cpu-high', desc: 'CPU above 80% for 15 minutes', metric: 'Percentage CPU', op: 'GreaterThan', threshold: 80, agg: 'Average', window: 'PT15M', sev: 2 }
  { name: 'cpu-credits-low', desc: 'Burst credits nearly spent; the VM will be throttled', metric: 'CPU Credits Remaining', op: 'LessThan', threshold: 20, agg: 'Minimum', window: 'PT15M', sev: 2 }
  { name: 'memory-low', desc: 'Less than 100 MB of memory available', metric: 'Available Memory Bytes', op: 'LessThan', threshold: 100000000, agg: 'Average', window: 'PT15M', sev: 2 }
  { name: 'vm-unavailable', desc: 'Azure reports the VM as unavailable', metric: 'VmAvailabilityMetric', op: 'LessThan', threshold: 1, agg: 'Minimum', window: 'PT5M', sev: 1 }
]

resource vmAlerts 'Microsoft.Insights/metricAlerts@2018-03-01' = [
  for a in vmMetricAlerts: {
    name: '${name}-${a.name}'
    location: 'global'
    tags: tags
    properties: {
      description: a.desc
      severity: a.sev
      enabled: true
      scopes: [vm.id]
      evaluationFrequency: 'PT5M'
      windowSize: a.window
      criteria: {
        'odata.type': 'Microsoft.Azure.Monitor.SingleResourceMultipleMetricCriteria'
        allOf: [
          { name: 'c', criterionType: 'StaticThresholdCriterion', metricName: a.metric, metricNamespace: 'Microsoft.Compute/virtualMachines', operator: a.op, threshold: a.threshold, timeAggregation: a.agg }
        ]
      }
      actions: [{ actionGroupId: actionGroup.id }]
    }
  }
]

resource siteDownAlert 'Microsoft.Insights/metricAlerts@2018-03-01' = {
  name: '${name}-site-down'
  location: 'global'
  tags: tags
  properties: {
    description: 'The public HTTPS health check failed'
    severity: 1
    enabled: true
    scopes: [webTest.id, appInsights.id]
    evaluationFrequency: 'PT5M'
    windowSize: 'PT15M'
    criteria: {
      'odata.type': 'Microsoft.Azure.Monitor.WebtestLocationAvailabilityCriteria'
      webTestId: webTest.id
      componentId: appInsights.id
      failedLocationCount: 1
    }
    actions: [{ actionGroupId: actionGroup.id }]
  }
}

resource slowAlert 'Microsoft.Insights/metricAlerts@2018-03-01' = {
  name: '${name}-slow'
  location: 'global'
  tags: tags
  properties: {
    description: 'The health check took over 2 seconds'
    severity: 3
    enabled: true
    scopes: [appInsights.id]
    evaluationFrequency: 'PT15M'
    windowSize: 'PT30M'
    criteria: {
      'odata.type': 'Microsoft.Azure.Monitor.SingleResourceMultipleMetricCriteria'
      allOf: [
        { name: 'c', criterionType: 'StaticThresholdCriterion', metricName: 'availabilityResults/duration', metricNamespace: 'microsoft.insights/components', operator: 'GreaterThan', threshold: 2000, timeAggregation: 'Average' }
      ]
    }
    actions: [{ actionGroupId: actionGroup.id }]
  }
}

var logAlerts = [
  {
    name: 'app-errors'
    desc: 'The app logged an exception'
    query: 'Syslog | where ProcessName == "churn-radar" | where SyslogMessage has_any ("Traceback", "Uncaught app exception", "MemoryError")'
  }
  {
    name: 'disk-high'
    desc: 'Disk more than 85% full'
    query: 'Perf | where ObjectName == "Logical Disk" and CounterName == "% Used Space" and InstanceName == "/" and CounterValue > 85'
  }
]

resource logAlertRules 'Microsoft.Insights/scheduledQueryRules@2023-03-15-preview' = [
  for a in logAlerts: {
    name: '${name}-${a.name}'
    location: location
    tags: tags
    properties: {
      description: a.desc
      severity: 2
      enabled: true
      scopes: [workspace.id]
      evaluationFrequency: 'PT15M'
      windowSize: 'PT15M'
      criteria: {
        allOf: [
          { query: a.query, timeAggregation: 'Count', operator: 'GreaterThan', threshold: 0, failingPeriods: { numberOfEvaluationPeriods: 1, minFailingPeriodsToAlert: 1 } }
        ]
      }
      actions: { actionGroups: [actionGroup.id] }
    }
  }
]

// ---------- Monitoring workbook (the dashboard) ----------
var predictions = 'Syslog | where ProcessName == "churn-radar" | extend e = parse_json(extract(@"(\\{.*\\})", 1, SyslogMessage)) | where tostring(e.event) == "prediction"'
var workbookItems = [
  { type: 1, name: 'title', content: { json: '# Churn Radar in production\n${siteUrl} · VM `${name}` (${vmSize}) · alerts to the `${actionGroup.name}` action group' } }
  {
    type: 3
    name: 'uptime'
    content: {
      version: 'KqlItem/1.0'
      title: 'Uptime: health checks passing (%)'
      query: 'AppAvailabilityResults | summarize Uptime = 100.0 * countif(Success == true) / count() by bin(TimeGenerated, 1h) | render timechart'
      queryType: 0
      resourceType: 'microsoft.operationalinsights/workspaces'
      crossComponentResources: [workspace.id]
      visualization: 'timechart'
      size: 0
    }
    customWidth: '50'
  }
  {
    type: 3
    name: 'latency'
    content: {
      version: 'KqlItem/1.0'
      title: 'Response time from outside (ms)'
      query: 'AppAvailabilityResults | summarize p50 = percentile(DurationMs, 50), p95 = percentile(DurationMs, 95) by bin(TimeGenerated, 1h) | render timechart'
      queryType: 0
      resourceType: 'microsoft.operationalinsights/workspaces'
      crossComponentResources: [workspace.id]
      visualization: 'timechart'
      size: 0
    }
    customWidth: '50'
  }
  {
    type: 3
    name: 'predictions'
    content: {
      version: 'KqlItem/1.0'
      title: 'Predictions served per hour'
      query: '${predictions} | summarize Predictions = count(), HighRisk = countif(tostring(e.risk) == "High") by bin(TimeGenerated, 1h) | render columnchart'
      queryType: 0
      resourceType: 'microsoft.operationalinsights/workspaces'
      crossComponentResources: [workspace.id]
      visualization: 'barchart'
      size: 0
    }
    customWidth: '50'
  }
  {
    type: 3
    name: 'resources'
    content: {
      version: 'KqlItem/1.0'
      title: 'CPU, memory and disk used (%)'
      query: 'Perf | where (ObjectName == "Processor" and InstanceName == "_Total") or ObjectName == "Memory" or (ObjectName == "Logical Disk" and InstanceName == "/") | where CounterName in ("% Processor Time", "% Used Memory", "% Used Space") | summarize avg(CounterValue) by CounterName, bin(TimeGenerated, 15m) | render timechart'
      queryType: 0
      resourceType: 'microsoft.operationalinsights/workspaces'
      crossComponentResources: [workspace.id]
      visualization: 'timechart'
      size: 0
    }
    customWidth: '50'
  }
  {
    type: 3
    name: 'latest'
    content: {
      version: 'KqlItem/1.0'
      title: 'Latest predictions (app logs)'
      query: '${predictions} | project TimeGenerated, probability = todouble(e.probability), risk = tostring(e.risk), contract = tostring(e.contract), latency_ms = todouble(e.latency_ms) | order by TimeGenerated desc | take 20'
      queryType: 0
      resourceType: 'microsoft.operationalinsights/workspaces'
      crossComponentResources: [workspace.id]
      visualization: 'table'
      size: 0
    }
    customWidth: '50'
  }
  {
    type: 3
    name: 'errors'
    content: {
      version: 'KqlItem/1.0'
      title: 'App errors and deploys'
      query: 'Syslog | where ProcessName == "churn-radar" or ProcessName == "churn-radar-deploy" | where SyslogMessage has_any ("Traceback", "Uncaught app exception", "=== deploy", "healthy after", "did not become healthy") | project TimeGenerated, ProcessName, SyslogMessage | order by TimeGenerated desc | take 20'
      queryType: 0
      resourceType: 'microsoft.operationalinsights/workspaces'
      crossComponentResources: [workspace.id]
      visualization: 'table'
      size: 0
    }
    customWidth: '50'
  }
]

resource workbook 'Microsoft.Insights/workbooks@2023-06-01' = {
  name: guid(resourceGroup().id, 'churn-radar-workbook')
  location: location
  tags: tags
  kind: 'shared'
  properties: {
    displayName: 'Churn Radar monitoring'
    category: 'workbook'
    sourceId: workspace.id
    serializedData: string({ version: 'Notebook/1.0', items: workbookItems, fallbackResourceIds: [workspace.id] })
  }
}

// ---------- Optional: redeploy from GitHub Actions without stored secrets (OIDC) ----------
resource deployIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = if (!empty(gitHubRepo)) {
  name: '${name}-github-deploy'
  location: location
  tags: tags
}

resource federation 'Microsoft.ManagedIdentity/userAssignedIdentities/federatedIdentityCredentials@2023-01-31' = if (!empty(gitHubRepo)) {
  parent: deployIdentity
  name: 'github-main'
  properties: {
    issuer: 'https://token.actions.githubusercontent.com'
    subject: 'repo:${gitHubRepo}:ref:refs/heads/${branch}'
    audiences: ['api://AzureADTokenExchange']
  }
}

var vmContributor = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '9980e02c-c2be-4d73-94e8-173b1dc7cf3c')

resource deployRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (!empty(gitHubRepo)) {
  name: guid(vm.id, 'github-deploy', vmContributor)
  scope: vm
  properties: {
    roleDefinitionId: vmContributor
    principalId: deployIdentity!.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

output appUrl string = siteUrl
output workbookUrl string = 'https://portal.azure.com/#@/resource${workbook.id}/workbook'
output vmName string = vm.name
output githubClientId string = empty(gitHubRepo) ? '' : deployIdentity!.properties.clientId
output tenantId string = tenant().tenantId
output subscriptionId string = subscription().subscriptionId
