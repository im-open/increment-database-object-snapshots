$SnapshotTypeCodes = @{
    Tables               = @('U')
    Views                = @('V')
    StoredProcedures     = @('P', 'PC')
    Sequences            = @('SO')
    Synonyms             = @('SN')
    UserDefinedFunctions = @('FN', 'IF', 'TF', 'FS', 'FT')
}

function Remove-OrphanedSnapshots {
    param (
        [string]$instanceName,
        [string]$dbName,
        [string]$snapshotPath,
        [string[]]$types,
        [string[]]$excludedSchemas,
        [string[]]$excludedObjects
    )

    $existing = @{}
    $typeByCode = @{}
    foreach ($type in $types) {
        $existing[$type] = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($code in $SnapshotTypeCodes[$type]) { $typeByCode[$code] = $type }
    }

    $connection = New-Object System.Data.SqlClient.SqlConnection "Server=$instanceName;Database=$dbName;Integrated Security=True;"
    $connection.Open()
    try {
        $command = $connection.CreateCommand()
        $command.CommandText = "SELECT RTRIM(type), SCHEMA_NAME(schema_id), name FROM sys.objects WHERE is_ms_shipped = 0 AND type IN ('$($typeByCode.Keys -join "','")')"
        $reader = $command.ExecuteReader()
        while ($reader.Read()) {
            if ($excludedSchemas -notcontains $reader.GetString(1)) {
                $null = $existing[$typeByCode[$reader.GetString(0)]].Add($reader.GetString(1) + '.' + $reader.GetString(2))
            }
        }
        $reader.Close()
    }
    finally {
        $connection.Close()
    }

    # An empty result almost certainly means the wrong database, which would otherwise wipe every snapshot.
    if (($existing.Values | Measure-Object -Property Count -Sum).Sum -eq 0) {
        throw "No objects found in database '$dbName'; refusing to remove snapshot files."
    }

    foreach ($set in $existing.Values) {
        foreach ($name in $excludedObjects) { $null = $set.Remove($name) }
    }

    $removed = 0
    foreach ($type in $types) {
        $folder = Join-Path $snapshotPath (Get-FolderForDbObjectType -typeName $type)
        if (!(Test-Path -LiteralPath $folder)) {
            continue
        }

        foreach ($file in [System.IO.Directory]::GetFiles((Convert-Path -LiteralPath $folder), '*.sql')) {
            if (!$existing[$type].Contains([System.IO.Path]::GetFileNameWithoutExtension($file))) {
                Write-Host "Removing orphaned snapshot $file"
                [System.IO.File]::Delete($file)
                $removed++
            }
        }
    }
    Write-Host "Removed $removed orphaned snapshot file(s)."
}
