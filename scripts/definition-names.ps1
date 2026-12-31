$DefinitionIdentifier = '(?:\[(?:[^\]]|\]\])+\]|"(?:[^"]|"")+"|[\w@#$]+)'
# Atomic so a trailing comment can't be backtracked into and its punctuation read as a name separator.
$DefinitionGap = '(?>\s+|--[^\r\n]*|/\*[\s\S]*?\*/)'
$DefinitionHeader = [regex]::new(
    "\A$DefinitionGap*(?:CREATE$DefinitionGap+(?:OR$DefinitionGap+ALTER$DefinitionGap+)?|ALTER$DefinitionGap+)(?:PROC(?:EDURE)?|VIEW|FUNCTION|TRIGGER)$DefinitionGap+(?<part>$DefinitionIdentifier)(?:$DefinitionGap*\.$DefinitionGap*(?<part>$DefinitionIdentifier)){0,2}",
    'IgnoreCase, Compiled')

function ConvertFrom-QuotedIdentifier([string]$identifier) {
    if ($identifier.StartsWith('[')) { return $identifier.Substring(1, $identifier.Length - 2).Replace(']]', ']') }
    if ($identifier.StartsWith('"')) { return $identifier.Substring(1, $identifier.Length - 2).Replace('""', '"') }
    return $identifier
}

# sp_rename and ALTER SCHEMA ... TRANSFER leave the old name in sys.sql_modules, and SMO hides it by rewriting the header.
function Get-StaleDefinitionNames {
    param (
        [string]$instanceName,
        [string]$dbName,
        [string]$objectsJson
    )

    $connection = New-Object System.Data.SqlClient.SqlConnection "Server=$instanceName;Database=$dbName;Integrated Security=True;"
    $connection.Open()
    try {
        $command = $connection.CreateCommand()
        $command.CommandText = @"
SELECT o.type_desc, SCHEMA_NAME(o.schema_id), o.name, m.definition
FROM OPENJSON(@objects) WITH (schemaName sysname, objectName sysname) AS j
    JOIN sys.objects AS changed ON changed.object_id = OBJECT_ID(QUOTENAME(j.schemaName) + '.' + QUOTENAME(j.objectName))
    JOIN sys.objects AS o ON o.object_id = changed.object_id OR (o.parent_object_id = changed.object_id AND o.type = 'TR')
    JOIN sys.sql_modules AS m ON m.object_id = o.object_id
WHERE o.type IN ('V', 'P', 'FN', 'IF', 'TF', 'TR') AND m.definition IS NOT NULL
"@
        $null = $command.Parameters.AddWithValue('@objects', $objectsJson)
        $reader = $command.ExecuteReader()
        $seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        while ($reader.Read()) {
            $schema = $reader.GetString(1)
            $name = $reader.GetString(2)
            $match = $DefinitionHeader.Match($reader.GetString(3))
            if (!$match.Success -or !$seen.Add("$schema.$name")) {
                continue
            }

            $parts = @($match.Groups['part'].Captures | ForEach-Object { ConvertFrom-QuotedIdentifier $_.Value })
            $headerName = $parts[-1]
            $headerSchema = if ($parts.Count -ge 2) { $parts[-2] } else { $schema }
            if (![string]::Equals($headerName, $name, 'OrdinalIgnoreCase') -or ![string]::Equals($headerSchema, $schema, 'OrdinalIgnoreCase')) {
                [pscustomobject]@{ Type = $reader.GetString(0); ObjectName = "$schema.$name"; DefinitionName = $parts -join '.' }
            }
        }
        $reader.Close()
    }
    finally {
        $connection.Close()
    }
}
