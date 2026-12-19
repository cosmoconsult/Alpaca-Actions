param(
    [Hashtable] $Parameters
)

Write-AlpacaOutput "Using COSMO Alpaca override"

#Create and Prepare TempDir
$tempDir = Join-Path ([System.IO.Path]::GetTempPath()) ([System.IO.Path]::GetRandomFileName())
New-Item -Path $tempDir -ItemType Directory -ErrorAction SilentlyContinue | Out-Null


if ($env:ALPACA_CONTAINER_IMAGE_READY) {
    Write-AlpacaDebug "ALPACA_CONTAINER_IMAGE_READY is already set to '$env:ALPACA_CONTAINER_IMAGE_READY'. Skipping wait."
}
else {
    Write-AlpacaGroupStart "Wait for image to be ready"
    Wait-AlpacaContainerImageReady -Token $env:_token -ContainerName $env:ALPACA_CONTAINER_ID
    Write-AlpacaDebug "Set ALPACA_CONTAINER_IMAGE_READY to '$true'"
    $env:ALPACA_CONTAINER_IMAGE_READY = $true
    Write-AlpacaGroupEnd
}

if ($env:ALPACA_CONTAINER_READY) {
    Write-AlpacaDebug "ALPACA_CONTAINER_READY is already set to '$env:ALPACA_CONTAINER_READY'. Skipping wait."
}
else {
    Write-AlpacaGroupStart "Wait for container to be ready"
    Wait-AlpacaContainerReady -Token $env:_token -ContainerName $env:ALPACA_CONTAINER_ID
    Write-AlpacaDebug "Set ALPACA_CONTAINER_READY to '$true'"
    $env:ALPACA_CONTAINER_READY = $true
    Write-AlpacaGroupEnd
}


$publishedAppInfos = Get-Variable -Name alpacaPublishedAppInfos -ValueOnly -Scope Script -ErrorAction Ignore
if ($null -eq $publishedAppInfos) {
    $publishedAppInfos = Get-AlpacaAppInfo -Token $env:_token -ContainerName $env:ALPACA_CONTAINER_ID
    Set-Variable -Name alpacaPublishedAppInfos -Value $publishedAppInfos -Scope Script
}

$compilerFolder = (GetCompilerFolder)

# Collect output app infos
$outputAppInfos = @()
$outputAppFiles = $apps + $testApps + $bcptTestApps
if ($outputAppFiles) {
    $getAppInfoSplat = @{
        AppFiles       = $outputAppFiles
        compilerFolder = $compilerFolder
    }
    if ($outputFolder -and (Test-Path $outputFolder)) {
        $getAppInfoSplat.cacheAppInfoPath = (Join-Path $outputFolder 'cache_AppInfo.json')
    }
    $outputAppInfos += GetAppInfo @getAppInfoSplat
}

# Collect project dependencies app infos
$projectDependenciesAppInfos = @()
$projectDependenciesFolder = Join-Path $env:GITHUB_WORKSPACE '.dependencies'
if (Test-Path $projectDependenciesFolder) {
    $projectDependenciesAppFiles = @(Get-ChildItem -Path $projectDependenciesFolder -Recurse -File -Filter *.app | ForEach-Object { $_.FullName } | Select-Object -Unique)
    if ($projectDependenciesAppFiles) {
        $projectDependenciesAppInfos += GetAppInfo -AppFiles $projectDependenciesAppFiles -compilerFolder $compilerFolder -cacheAppInfoPath (Join-Path $projectDependenciesFolder 'cache_AppInfo.json')
    }
}

# Collect parameter app infos
$appInfos = @()
if ($Parameters.appFile) {
    $appFiles = @()
    $appFiles += CopyAppFilesToFolder -appFiles $Parameters.appFile -folder $tempDir
    foreach ($appFile in $appFiles) {
        $appInfos += GetAppInfo -AppFiles $appFile -compilerFolder $compilerFolder
    }
}

Write-AlpacaGroupStart "Apps:"

$appInfos = $appInfos | ForEach-Object {
    $appInfo = $_
    $appFile = (Resolve-Path -Path $appInfo.Path).Path
    $appLabel = '{0}, {1}, {2}, {3}' -f $appInfo.Id, $appInfo.Name, $appInfo.Publisher, $appInfo.Version

    # Skip unhandled apps
    $appComment = "skip"

    try {
        $outputAppInfo = $outputAppInfos | Where-Object { $_.Id -eq $appInfo.Id } | Sort-Object -Property @{Expression = { [Version]$_.Version }; Descending = $true } | Select-Object -First 1
        if ($outputAppInfo) {
            $appComment = "publish output app"
            if ($outputAppInfo.Version -ne $appInfo.Version) {
                $appComment = "publish other version of output app"
            }
            return $appInfo
        }

        $publishedAppInfo = $publishedAppInfos | Where-Object { $_.Id -eq $appInfo.Id } | Sort-Object -Property @{Expression = { [Version]$_.Version }; Descending = $true } | Select-Object -First 1

        $projectDependencyAppInfo = $projectDependenciesAppInfos | Where-Object { $_.Id -eq $appInfo.Id } | Sort-Object -Property @{Expression = { [Version]$_.Version }; Descending = $true } | Select-Object -First 1
        if ($projectDependencyAppInfo) {
            if ($publishedAppInfo -and [Version]$publishedAppInfo.Version -ge [Version]$appInfo.Version) {
                $appComment = "skip - project dependency app already installed with same or higher version $($publishedAppInfo.Version)"
                return
            }
            $appComment = "publish project dependency app"
            return $appInfo
        }

        if ($publishedAppInfo) {
            $appComment = "skip - app already installed with version $($publishedAppInfo.Version)"
            return
        }

        $appComment = "publish app"
        return $appInfo
    }
    finally {
        Write-AlpacaOutput "- $appComment '$appFile' ($appLabel)"
    }
}

Write-AlpacaGroupEnd

if ($appInfos) {
    $appFiles = @($appInfos.Path)
    if ($appFiles.Count -gt 1) {
        Write-AlpacaOutput "Sorting apps by dependencies"
        $appFiles = Sort-AppFilesByDependencies -appFiles $appFiles
    }

    $alpacaSettings = Get-AlpacaALGoSettings -Settings ($env:Settings | ConvertFrom-Json)
    $syncMode = 'Add'
    if ($Parameters.ContainsKey('syncMode') -and $Parameters['syncMode'] -eq 'ForceSync') {
        $syncMode = 'ForceSync'
    }

    # Without a configured scope, the API uses its default
    $scopeParameters = @{}
    if ($alpacaSettings.deployScope) {
        $scopeParameters['DeployScope'] = $alpacaSettings.deployScope
    }

    Publish-AlpacaApps -Token $env:_token `
        -ContainerName $env:ALPACA_CONTAINER_ID `
        -AppFiles $appFiles `
        -SyncMode $syncMode `
        @scopeParameters

    $publishedAppInfos += $appInfos
    Set-Variable -Name alpacaPublishedAppInfos -Value $publishedAppInfos -Scope Script
}

if ($AlGoPublishBcContainerApp) {
    Write-AlpacaOutput "Invoking AL-Go override"
    Invoke-Command -ScriptBlock $AlGoPublishBcContainerApp -ArgumentList $Parameters
}

if (Test-Path "$tempDir") {
    Remove-Item -Path $tempDir -Recurse -Force -ErrorAction SilentlyContinue
}

