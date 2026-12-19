$script:MaxDeployRequestBytes = 300000000
$script:MultipartOverheadBytes = 1MB
$script:CompletedExecStates = @('CompletedSuccessfully', 'CompletedWithError')
$script:GroupStartPattern = '^\s*(::group::|##\[group\])(?<name>.*)$'
$script:GroupEndPattern = '^\s*(::endgroup::|##\[endgroup\])'

# The API omits null properties, so read optional status fields without failing under strict mode
function Get-AlpacaExecStatusValue {
    param(
        [object] $ExecStatus,
        [Parameter(Mandatory = $true)]
        [string] $Name
    )

    if ($null -eq $ExecStatus) {
        return $null
    }
    if ($ExecStatus -is [System.Collections.IDictionary]) {
        if ($ExecStatus.Contains($Name)) { return $ExecStatus[$Name] }
        return $null
    }
    $property = $ExecStatus.PSObject.Properties[$Name]
    if ($property) {
        return $property.Value
    }
    return $null
}

function Publish-AlpacaApps {
    param(
        [Parameter(Mandatory = $true)]
        [string] $Token,
        [Parameter(Mandatory = $true)]
        [string] $ContainerName,
        [Parameter(Mandatory = $true)]
        [string[]] $AppFiles,
        [ValidateSet('Tenant', 'Global', 'Dev')]
        [string] $DeployScope,
        [ValidateSet('Add', 'ForceSync')]
        [string] $SyncMode = 'Add',
        [int] $TimeoutMinutes = 60,
        [int] $PollIntervalSeconds = 10
    )

    $files = @($AppFiles | ForEach-Object { Get-Item -LiteralPath $_ -ErrorAction Stop })
    $totalBytes = ($files | Measure-Object -Property Length -Sum).Sum
    if (($totalBytes + $script:MultipartOverheadBytes) -gt $script:MaxDeployRequestBytes) {
        throw ("The apps to publish have a total size of {0:N1} MB, which exceeds the COSMO Alpaca deployment limit of {1:N0} MB per request." -f ($totalBytes / 1MB), ($script:MaxDeployRequestBytes / 1MB))
    }

    Write-AlpacaGroupStart "Publish $($files.Count) app(s) to container (scope: $(if ($DeployScope) { $DeployScope } else { 'API default' }), sync mode: $SyncMode)"
    try {
        $form = @{
            appImportSyncMode = $SyncMode
        }
        # Without a scope, the API uses its default
        if ($DeployScope) {
            $form['deployScope'] = $DeployScope
        }
        for ($index = 0; $index -lt $files.Count; $index++) {
            Write-AlpacaOutput "- $($files[$index].Name)"
            $form["Uploads[$index].File"] = $files[$index]
            $form["Uploads[$index].Target"] = 'App'
        }

        $headers = Get-AlpacaAuthenticationHeaders -Token $Token
        $apiUrl = Get-AlpacaEndpointUrlWithParam -Controller 'Container' -Endpoint 'Exec' -Ressource $ContainerName -RouteSuffix 'deployArtifacts'
        Write-AlpacaDebug "Starting deployment via $apiUrl"
        # No retries: the server may already have started the deployment, and a retry would start a second one
        $execStatus = Invoke-AlpacaApiRequest -Url $apiUrl -Method 'Post' -Headers $headers -Form $form
        $execId = Get-AlpacaExecStatusValue -ExecStatus $execStatus -Name 'id'
        if (-not $execId) {
            throw "COSMO Alpaca did not return a deployment id for container '$ContainerName'"
        }
        Write-AlpacaDebug "Deployment '$execId' started"

        $execStatus = Wait-AlpacaExecStatus -Token $Token -ContainerName $ContainerName -ExecId $execId `
            -TimeoutMinutes $TimeoutMinutes -PollIntervalSeconds $PollIntervalSeconds

        if ((Get-AlpacaExecStatusValue -ExecStatus $execStatus -Name 'state') -ne 'CompletedSuccessfully') {
            $message = "Publishing apps to container '$ContainerName' failed"
            $errorSummary = Get-AlpacaExecStatusValue -ExecStatus $execStatus -Name 'errorSummary'
            if ($errorSummary) {
                $message += ": $errorSummary"
            }
            $stdErr = Get-AlpacaExecStatusValue -ExecStatus $execStatus -Name 'stdErr'
            if ($stdErr) {
                Write-AlpacaError ("Deployment error output:`n" + ((@("$stdErr" -split "\r?\n") | Select-Object -Last 50) -join "`n")) -WithoutGitHubAnnotation
            }
            throw $message
        }
        Write-AlpacaOutput "Apps published successfully"
    }
    finally {
        Write-AlpacaGroupEnd
    }
}
Export-ModuleMember -Function Publish-AlpacaApps

function Wait-AlpacaExecStatus {
    param(
        [Parameter(Mandatory = $true)]
        [string] $Token,
        [Parameter(Mandatory = $true)]
        [string] $ContainerName,
        [Parameter(Mandatory = $true)]
        [string] $ExecId,
        [int] $TimeoutMinutes = 60,
        [int] $PollIntervalSeconds = 10,
        [int] $MaxConsecutivePollErrors = 30
    )

    $headers = Get-AlpacaAuthenticationHeaders -Token $Token
    $statusUrl = Get-AlpacaEndpointUrlWithParam -Controller 'Container' -Endpoint 'Exec' -Ressource $ContainerName -RouteSuffix $ExecId
    $deadline = (Get-Date).AddMinutes($TimeoutMinutes)
    $takenLines = 0
    $pollErrors = 0
    $openGroups = 0

    try {
        while ($true) {
            $execStatus = $null
            try {
                $execStatus = Invoke-AlpacaApiRequest -Url $statusUrl -Method 'Get' -Headers $headers -TimeoutSec 60
                $pollErrors = 0
            }
            catch {
                $pollErrors++
                if ($pollErrors -gt $MaxConsecutivePollErrors) {
                    throw "Could not get the status of deployment '$ExecId' in container '$ContainerName'`n$_"
                }
                Write-AlpacaDebug "Error while getting the status of deployment '$ExecId': $_"
            }

            if ($execStatus) {
                $isCompleted = (Get-AlpacaExecStatusValue -ExecStatus $execStatus -Name 'state') -in $script:CompletedExecStates
                $lines = @("$(Get-AlpacaExecStatusValue -ExecStatus $execStatus -Name 'stdOut')" -split "\r?\n")
                # While running, the last line may still be incomplete; print it once the deployment finished
                $completeLines = if ($isCompleted) { $lines.Count } else { $lines.Count - 1 }
                if ($completeLines -gt $takenLines) {
                    foreach ($line in ($lines | Select-Object -Skip $takenLines -First ($completeLines - $takenLines))) {
                        if ([string]::IsNullOrWhiteSpace($line)) {
                            continue
                        }
                        # Container scripts emit GitHub group markers; map them to Alpaca groups to keep the log nesting
                        if ($line -match $script:GroupStartPattern) {
                            Write-AlpacaGroupStart $(if ($Matches['name']) { $Matches['name'] } else { 'Deployment' })
                            $openGroups++
                        }
                        elseif ($line -match $script:GroupEndPattern) {
                            if ($openGroups -gt 0) {
                                Write-AlpacaGroupEnd
                                $openGroups--
                            }
                        }
                        else {
                            Write-AlpacaOutput $line
                        }
                    }
                    $takenLines = $completeLines
                }

                if ($isCompleted) {
                    return $execStatus
                }
            }

            if ((Get-Date) -ge $deadline) {
                throw "Deployment '$ExecId' in container '$ContainerName' did not complete within $TimeoutMinutes minutes and may still be running"
            }
            Start-Sleep -Seconds $PollIntervalSeconds
        }
    }
    finally {
        for (; $openGroups -gt 0; $openGroups--) {
            Write-AlpacaGroupEnd
        }
    }
}
Export-ModuleMember -Function Wait-AlpacaExecStatus
