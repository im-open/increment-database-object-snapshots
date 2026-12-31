param (
    [string]$dbName, # name of the database
    [string]$instanceName, # the name of the SQL Server instance
    [string]$snapshotPath,
    [array]$excludedDbObjects = @(),
    [string]$objectsToIncrement = "[]",
    [int]$parallelism = 4,
    [bool]$usePlanGuide = $true,
    [bool]$removeOrphanedSnapshots = $false,
    [bool]$failOnStaleDefinitions = $false
)

. $PSScriptRoot\snapshot-types.ps1
. $PSScriptRoot\smo-scripting-options.ps1
. $PSScriptRoot\path-finder.ps1
. $PSScriptRoot\synonyms.ps1
. $PSScriptRoot\exception-utilities.ps1
. $PSScriptRoot\plan-guide.ps1
. $PSScriptRoot\orphaned-snapshots.ps1
. $PSScriptRoot\definition-names.ps1

Import-Module SqlServer -MinimumVersion 21.0

$ServerInstance = New-Object -TypeName "Microsoft.SqlServer.Management.Smo.Server" -ArgumentList $instanceName
$AllIncludedTypes = Get-AllTypes
$IncrementalTypes = Get-IncrementalTypes
$ExcludedSchemas = Get-ExcludedSchemas
$ExcludedObjects = (Get-ExcludedObjects) + $excludedDbObjects

# $ChangedObjects = Get-ChangedObjects -dbName $dbName -instanceName $instanceName
$Db = $serverInstance.Databases[$dbName]
$ParsedObjectsToIncrement = $objectsToIncrement | ConvertFrom-Json

if ($ParsedObjectsToIncrement) {
    $StaleDefinitions = @(Get-StaleDefinitionNames -instanceName $instanceName -dbName $dbName `
        -objectsJson (ConvertTo-Json -InputObject @($ParsedObjectsToIncrement) -Compress))
    foreach ($Stale in $StaleDefinitions) {
        Write-Host "::$(if ($failOnStaleDefinitions) { 'error' } else { 'warning' })::$($Stale.Type) $($Stale.ObjectName) is still defined as $($Stale.DefinitionName). It was renamed or moved to another schema; re-create it with CREATE OR ALTER under its new name."
    }
    if ($failOnStaleDefinitions -and $StaleDefinitions.Count -gt 0) {
        throw "$($StaleDefinitions.Count) object definition(s) do not match their current schema or name."
    }
}

# Incremental items go first: they are the expensive ones, so starting them early shortens the tail.
$IncrementalWork = [System.Collections.Generic.List[object]]::new()
$FullWork = [System.Collections.Generic.List[object]]::new()

Write-Host "Creating all snapshot files."
foreach ($Type in $AllIncludedTypes) {
    $TypeFolder = Get-FolderForDbObjectType -typeName $Type
    $TypeSnapshotPath = Join-Path $snapshotPath $TypeFolder

    # create folders for type if we don't have one already
    if (!(Test-Path $TypeSnapshotPath)) {
        New-Item -ItemType Directory $TypeSnapshotPath | Out-Null
    }

    if ($Type -eq "Synonyms") {
        $SynonymScripts = @{}
        foreach ($Row in Get-SynonymScripts -dbName $dbName -instanceName $instanceName) {
            if ($Row -is [System.Data.DataRow] -and !$SynonymScripts.ContainsKey($Row.objectName)) {
                $SynonymScripts[$Row.objectName] = $Row
            }
        }
    }

    if ($IncrementalTypes -contains $Type) {
        $TypeObjects = $ParsedObjectsToIncrement | Where-Object { $_.objectType -eq $Type } | Sort-Object -Property operationType
        $CountOfObjectsByType = @($TypeObjects).Count
        $QueuedPaths = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)

        Write-Host "Incrementing $Type Snapshots of changed objects. ($CountOfObjectsByType)"
        foreach ($TypeObject in $TypeObjects) {
            $ObjectName = $TypeObject.schemaName + "." + $TypeObject.objectName
            $SnapshotFilePath = Join-Path $TypeSnapshotPath "$ObjectName.sql"

            # Remove the old file(s) before generating new ones
            if (Test-Path $SnapshotFilePath) {
                Remove-Item $SnapshotFilePath
            }

            if ($ExcludedObjects -contains $ObjectName -or $TypeObject.operationType -eq "D") {
                continue
            }

            if ($Type -eq "Synonyms") {
                try {
                    $Synonym = $SynonymScripts[$ObjectName]
                    Set-Content -Path $SnapshotFilePath -Value $Synonym.synonymScript
                }
                catch {
                    Write-Status "Error creating snapshot for $ObjectName `r`n $(Get-ExceptionDetails $_.Exception)"
                    throw
                }
            }
            elseif ($QueuedPaths.Add($SnapshotFilePath)) {
                # Duplicate entries for one object would race on the same file; one script produces the same end state.
                $IncrementalWork.Add([pscustomobject]@{ Type = $Type; Name = $TypeObject.objectName; Schema = $TypeObject.schemaName; Urn = $null; ObjectName = $ObjectName; Path = $SnapshotFilePath })
            }
        }
    }
    else {
        Write-Host "Generating $Type Snapshots."

        # Remove the old file(s) before generating new ones 
        Get-ChildItem $TypeSnapshotPath | Remove-Item -Recurse -Force

        foreach ($Objects in $Db.$Type) {
            $ObjectName = "$Objects".replace("[", "").replace("]", "").Replace("\\", "_")
            
            if ($ExcludedSchemas -contains $Objects.Schema -or $ExcludedObjects -contains $ObjectName) {
                continue
            }

            $SnapshotFilePath = Join-Path $TypeSnapshotPath "$ObjectName.sql"
            $FullWork.Add([pscustomobject]@{ Type = $Type; Name = $null; Schema = $null; Urn = $Objects.Urn.ToString(); ObjectName = $ObjectName; Path = $SnapshotFilePath })
        }
    }
}

if ($removeOrphanedSnapshots) {
    Write-Host "Removing snapshots of objects that no longer exist."
    Remove-OrphanedSnapshots -instanceName $instanceName -dbName $dbName -snapshotPath $snapshotPath `
        -types $IncrementalTypes -excludedSchemas $ExcludedSchemas -excludedObjects $ExcludedObjects
}

$WorkQueue = [System.Collections.Concurrent.ConcurrentQueue[object]]::new([object[]]($IncrementalWork + $FullWork))
$Failures = [System.Collections.Concurrent.ConcurrentQueue[object]]::new()
$WorkerCount = [Math]::Min([Math]::Max($parallelism, 1), $WorkQueue.Count)
$ScriptRoot = $PSScriptRoot

# Only the per-table query benefits, so leave the database untouched when no tables are being scripted.
$PlanGuideEnabled = $usePlanGuide -and ($IncrementalWork | Where-Object { $_.Type -eq "Tables" }) -and
    (Enable-SmoPlanGuide -instanceName $instanceName -dbName $dbName)

try {
    if ($WorkerCount -gt 0) {
        Write-Host "Scripting $($WorkQueue.Count) objects with $WorkerCount workers."
        1..$WorkerCount | ForEach-Object -ThrottleLimit $WorkerCount -Parallel {
            $queue = $using:WorkQueue
            $failures = $using:Failures
            . "$using:ScriptRoot\smo-scripting-options.ps1"

            # SMO objects are not thread-safe, so every worker gets its own connection and object graph.
            $server = New-Object -TypeName "Microsoft.SqlServer.Management.Smo.Server" -ArgumentList $using:instanceName
            $db = $server.Databases[$using:dbName]
            $options = Get-SmoScriptingOptions
            $collections = @{}
            $item = $null

            while ($failures.IsEmpty -and $queue.TryDequeue([ref]$item)) {
                try {
                    if ($item.Urn) {
                        if (!$collections.ContainsKey($item.Type)) {
                            $byUrn = [System.Collections.Generic.Dictionary[string, object]]::new()
                            foreach ($o in $db.($item.Type)) { $byUrn[$o.Urn.ToString()] = $o }
                            $collections[$item.Type] = $byUrn
                        }
                        $Objects = $collections[$item.Type][$item.Urn]
                    }
                    else {
                        $Objects = $db.($item.Type).Item($item.Name, $item.Schema)
                    }
                    $options.FileName = $item.Path
                    $Objects.Script($options)

                    # SMO creates the file even when it scripts nothing (e.g. system objects).
                    if ((Get-Item -LiteralPath $item.Path -ErrorAction Ignore).Length -eq 0) {
                        Remove-Item -LiteralPath $item.Path -ErrorAction Ignore
                    }
                }
                catch {
                    $failures.Enqueue([pscustomobject]@{ ObjectName = $item.ObjectName; Error = $_ })
                }
            }
        }
    }
}
finally {
    if ($PlanGuideEnabled) {
        if ($Failures.IsEmpty) {
            Assert-SmoPlanGuideUsed -instanceName $instanceName -dbName $dbName
        }
        Disable-SmoPlanGuide -instanceName $instanceName -dbName $dbName
    }
}

if (!$Failures.IsEmpty) {
    foreach ($Failure in $Failures) {
        Write-Status "Error creating snapshot for $($Failure.ObjectName) `r`n $(Get-ExceptionDetails $Failure.Error.Exception)"
    }
    throw $Failures.ToArray()[0].Error
}